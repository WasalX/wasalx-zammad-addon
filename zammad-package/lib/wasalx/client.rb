# SPDX-License-Identifier: AGPL-3.0-only
require 'base64'
# Copyright (c) 2026 WasalX
require 'digest'
require 'json'
require 'net/http'
require 'openssl'
require 'securerandom'
require 'timeout'
require 'uri'
require 'zlib'

module Wasalx
  class Client
    class RequestFailed < StandardError
      attr_reader :http_status, :code

      def initialize(message = nil, http_status: nil, code: nil)
        super(message)
        @http_status = http_status
        @code = code
      end

      def retryable?
        false
      end
    end

    class TemporaryRequestFailed < RequestFailed
      def retryable?
        true
      end
    end

    class PermanentRequestFailed < RequestFailed; end

    def self.post(path, payload, scope: 'zammad:outbound', actor: nil)
      request_json(Net::HTTP::Post, path, payload, scope: scope, actor: actor)
    end

    def self.get(path, scope: 'zammad:health', actor: nil)
      request_json(Net::HTTP::Get, path, nil, scope: scope, actor: actor)
    end

    def self.download(url, maximum_bytes, expected_content_type:, expected_sha256:)
      uri = parse_media_uri!(url)
      verify_media_origin!(uri)

      if !maximum_bytes.is_a?(Integer) || maximum_bytes < 1 || maximum_bytes > 50_000_000
        raise PermanentRequestFailed, 'WasalX media size is invalid'
      end

      raise PermanentRequestFailed, 'WasalX media digest is invalid' if !expected_sha256.to_s.match?(/\A[a-f0-9]{64}\z/)
      raise PermanentRequestFailed, 'WasalX media type is invalid' if expected_content_type.to_s.empty?

      request = Net::HTTP::Get.new(uri)
      request['Accept'] = 'application/octet-stream'
      request['Accept-Encoding'] = 'identity'
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme.downcase == 'https'
      http.verify_mode = OpenSSL::SSL::VERIFY_PEER if http.use_ssl?
      http.open_timeout = 5
      http.read_timeout = 30
      data = ''.b
      digest = Digest::SHA256.new
      http.start do |connection|
        connection.request(request) do |response|
          raise PermanentRequestFailed, 'WasalX media redirect was rejected' if response.is_a?(Net::HTTPRedirection)

          if !response.is_a?(Net::HTTPSuccess)
            error = retryable_status?(response.code.to_i) ? TemporaryRequestFailed : PermanentRequestFailed
            raise error.new("WasalX media returned HTTP #{response.code}", http_status: response.code.to_i)
          end
          raw_length = response['Content-Length']
          raise PermanentRequestFailed, 'WasalX media size changed' unless raw_length&.match?(/\A[1-9][0-9]*\z/)

          length = Integer(raw_length, 10)
          raise PermanentRequestFailed, 'WasalX media size changed' if length != maximum_bytes

          content_type = response['Content-Type'].to_s.split(';', 2).first
          raise PermanentRequestFailed, 'WasalX media type changed' if content_type != expected_content_type

          response.read_body do |chunk|
            raise PermanentRequestFailed, 'WasalX media size changed' if data.bytesize + chunk.bytesize > maximum_bytes

            data << chunk
            digest.update(chunk)
          end
        end
      end
      raise PermanentRequestFailed, 'WasalX media size changed' if data.bytesize != maximum_bytes
      raise PermanentRequestFailed, 'WasalX media digest changed' if digest.hexdigest != expected_sha256

      { data: data, content_type: expected_content_type }
    rescue Timeout::Error, SocketError, EOFError, SystemCallError, OpenSSL::SSL::SSLError => e
      raise TemporaryRequestFailed, "WasalX media request failed (#{e.class.name})"
    end

    def self.parse_media_uri!(url)
      raise PermanentRequestFailed, 'WasalX media URL is invalid' unless url.is_a?(String) && !url.strip.empty?

      uri = URI.parse(url)
      valid = %w[http https].include?(uri.scheme&.downcase) && !uri.host.to_s.empty? &&
              uri.port.is_a?(Integer) && uri.port.between?(1, 65_535) &&
              !uri.user && !uri.password && !uri.fragment
      raise PermanentRequestFailed, 'WasalX media URL is invalid' unless valid

      uri
    rescue URI::InvalidURIError
      raise PermanentRequestFailed, 'WasalX media URL is invalid'
    end

    def self.allowed_media_origins!
      raw = ENV.fetch('WASALX_MEDIA_ALLOWED_ORIGINS', '')
      raise PermanentRequestFailed, 'WasalX media origin is not configured' if raw.strip.empty?

      raw.split(',', -1).map do |item|
        entry = item.strip
        raise PermanentRequestFailed, 'WasalX media origin is invalid' if entry.empty?

        origin = URI.parse(entry)
        valid = %w[http https].include?(origin.scheme&.downcase) && !origin.host.to_s.empty? &&
                origin.port.is_a?(Integer) && origin.port.between?(1, 65_535) &&
                !origin.user && !origin.password && !origin.query && !origin.fragment &&
                ['', '/'].include?(origin.path.to_s)
        raise PermanentRequestFailed, 'WasalX media origin is invalid' unless valid

        [origin.scheme.downcase, origin.host.downcase, origin.port]
      end
    rescue URI::InvalidURIError
      raise PermanentRequestFailed, 'WasalX media origin is invalid'
    end

    def self.verify_media_origin!(uri)
      origin = [uri.scheme.downcase, uri.host.downcase, uri.port]
      return if allowed_media_origins!.include?(origin)

      raise PermanentRequestFailed, 'WasalX media origin is not allowed'
    end

    def self.request_json(request_class, path, payload, scope:, actor:)
      uri = URI.join(ENV.fetch('WASALX_CONTROL_URL'), path)
      request = request_class.new(uri)
      request['Accept'] = 'application/json'
      body = payload ? payload.to_json : ''
      if payload
        request['Content-Type'] = 'application/json'
        request['Idempotency-Key'] = payload[:idempotency_key] if payload[:idempotency_key]
        request.body = body
      end
      group_header = actor ? actor_group_header(actor) : nil
      request['X-Wasalx-Zammad-Groups'] = group_header if group_header
      token = service_token(scope, actor, request.method, uri.request_uri, body, group_header)
      request['Authorization'] = "Bearer #{token}"
      request['X-Request-ID'] = SecureRandom.uuid
      request['User-Agent'] = 'WasalX-Zammad/0.5'
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme.downcase == 'https'
      http.verify_mode = OpenSSL::SSL::VERIFY_PEER if http.use_ssl?
      http.open_timeout = 5
      http.read_timeout = 15
      response = http.start do
        http.request(request)
      end
      if !response.is_a?(Net::HTTPSuccess)
        status = response.code.to_i
        error = retryable_status?(status) ? TemporaryRequestFailed : PermanentRequestFailed
        code = conflict_code(response.body) if status == 409
        raise error.new("WasalX returned HTTP #{response.code}", http_status: status, code: code)
      end

      parsed = JSON.parse(response.body)
      unless parsed.is_a?(Hash) || parsed.is_a?(Array)
        raise TemporaryRequestFailed, 'WasalX returned an invalid JSON value'
      end

      parsed
    rescue JSON::ParserError
      raise TemporaryRequestFailed, 'WasalX returned an invalid JSON response'
    rescue Timeout::Error, SocketError, EOFError, SystemCallError, OpenSSL::SSL::SSLError => e
      raise TemporaryRequestFailed, "WasalX request failed (#{e.class.name})"
    end

    def self.conflict_code(body)
      parsed = JSON.parse(body.to_s)
      parsed['code'] if parsed.is_a?(Hash) && parsed['code'].is_a?(String)
    rescue JSON::ParserError
      nil
    end

    def self.service_token(scope, actor, method, target, body, group_header = nil)
      now = Time.now.to_i
      claims = {
        iss: 'wasalx-zammad', aud: 'wasalx-control', sub: ENV.fetch('WASALX_ZAMMAD_INSTANCE_ID'),
        tenant_id: ENV.fetch('WASALX_TENANT_ID'), instance_id: ENV.fetch('WASALX_ZAMMAD_INSTANCE_ID'),
        scope: scope, iat: now, exp: now + 120, jti: SecureRandom.uuid,
        http_method: method, http_target: target, http_body_sha256: Digest::SHA256.hexdigest(body)
      }
      claims.merge!(actor_claims(actor, group_header)) if actor
      header = base64url({ alg: 'HS256', typ: 'JWT' }.to_json)
      payload = base64url(claims.to_json)
      signature = OpenSSL::HMAC.digest('SHA256', ENV.fetch('WASALX_SERVICE_JWT_SECRET'), "#{header}.#{payload}")
      "#{header}.#{payload}.#{base64url(signature)}"
    end

    def self.actor_group_header(actor)
      group_ids = Array(actor[:group_ids]).map(&:to_s).uniq
      valid = /\A[1-9][0-9]{0,15}\z/
      raise ArgumentError, 'Invalid Zammad agent groups' if group_ids.any? { |id| !id.match?(valid) }

      json = JSON.generate(group_ids)
      raise ArgumentError, 'Invalid Zammad agent groups' if json.bytesize > 128_000

      value = Base64.urlsafe_encode64(Zlib::Deflate.deflate(json, Zlib::BEST_SPEED), padding: false)
      raise ArgumentError, 'Invalid Zammad agent groups' if value.bytesize > 7_000

      value
    end

    def self.actor_claims(actor, group_header)
      user_id = actor.fetch(:user_id).to_s
      group_ids = Array(actor[:group_ids]).map(&:to_s).uniq
      valid = /\A[1-9][0-9]{0,15}\z/
      raise ArgumentError, 'Invalid Zammad agent identity' if !user_id.match?(valid)
      raise ArgumentError, 'Invalid Zammad agent groups' if group_header.nil?

      claims = { zammad_user_id: user_id, zammad_group_ids_sha256: Digest::SHA256.hexdigest(group_header),
                 zammad_group_admin: actor[:group_admin] == true }
      claims[:zammad_group_ids] = group_ids if group_ids.length <= 100
      # Read the package-owned binding, not a caller-supplied user preference.
      membership = WasalxMembership.find_by(user_id: user_id)
      if membership
        Wasalx::MembershipAccess.check!(User.find_by(id: user_id))
        if claims[:zammad_group_admin] && !%w[tenant_owner tenant_admin].include?(membership.portal_role)
          raise Exceptions::NotAuthorized, 'Workspace access is not available'
        end

        claims[:zammad_membership_revision] = membership.revision
      end
      claims
    end

    def self.base64url(value)
      Base64.urlsafe_encode64(value, padding: false)
    end

    def self.retryable_status?(status)
      [408, 425, 429].include?(status) || status >= 500
    end
    private_class_method :request_json, :conflict_code, :service_token, :actor_group_header,
                         :actor_claims, :base64url, :retryable_status?,
                         :parse_media_uri!, :allowed_media_origins!, :verify_media_origin!
  end
end
