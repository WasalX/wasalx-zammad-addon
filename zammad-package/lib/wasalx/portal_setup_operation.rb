# SPDX-License-Identifier: AGPL-3.0-only
require 'digest'
# Copyright (c) 2026 WasalX
require 'openssl'
require 'json'

module Wasalx
  # Shared request validation and receipted, idempotent writes for workspace setup records.
  module PortalSetupOperation
    class Conflict < StandardError; end

    def initialize(actor:, envelope:, authorizer:)
      @actor, @envelope = actor, envelope
      @input = envelope.fetch('input')
      @kind = envelope.fetch('operation')
      @authorizer = authorizer
    end

    private

    def authorize!(permission = nil)
      fresh = @authorizer.call
      raise Exceptions::Forbidden unless fresh && fresh.id == @actor.id
      @actor = fresh
      @actor.reload
      @actor.permissions!(permission) if permission
    end

    def keys!(allowed)
      raise ArgumentError unless @input.is_a?(Hash) && (@input.keys - allowed).empty?
    end

    def exact_keys!(required, optional = [])
      keys!(required + optional)
      raise ArgumentError unless (required - @input.keys).empty?
    end

    def id!(value)
      raise ArgumentError unless value.is_a?(String) && value.match?(/\A[1-9][0-9]{0,15}\z/)
      value.to_i
    end

    def uuid!(value)
      raise ArgumentError unless value.is_a?(String) && PortalDelegation::UUID.match?(value)
      value.downcase
    end

    def text!(value, maximum, blank: false)
      raise ArgumentError unless value.is_a?(String) && value.length <= maximum && (blank || value.strip.present?) && !value.match?(/[[:cntrl:]]/)
      value.strip
    end

    def page(model)
      limit = @input.fetch('limit', 100)
      raise ArgumentError unless limit.is_a?(Integer) && (1..100).cover?(limit)
      scope = model.reorder(id: :asc)
      scope = scope.where('id > ?', id!(@input['cursor'])) if @input['cursor']
      rows = scope.limit(limit + 1).to_a
      [rows.first(limit), rows.length > limit ? rows[limit - 1].id.to_s : nil]
    end

    def digest_version(value)
      OpenSSL::HMAC.hexdigest('SHA256', ENV.fetch('WASALX_SERVICE_JWT_SECRET'), JSON.generate(ServiceIdentity.canonical(value)))
    end

    def lock!(name)
      WasalxAdminOperation.connection.execute("SELECT pg_advisory_xact_lock(#{Digest::SHA256.hexdigest(name)[0, 15].to_i(16)})")
    end

    # Commits the native change and its receipt together. The operation lock is the
    # same one every other portal administration write and receipt lookup takes.
    def apply!(target_id, permission: nil)
      operation = uuid!(@input['operation_id'])
      digest = ServiceIdentity.digest({ operation: @kind, input: @input })
      Transaction.execute do
        lock!("portal-admin:#{operation}")
        authorize!(permission)
        if (row = WasalxAdminOperation.find_by(operation_id: operation))
          raise Conflict unless row.portal_user_id == @envelope['actor']['user_id'] && row.native_user_id == @actor.id &&
            row.kind == @kind && row.target_id == target_id && row.request_sha256 == digest && row.result['state'] == 'APPLIED'
          next row.result
        end
        result = { state: 'APPLIED' }.merge(yield)
        WasalxAdminOperation.create!(operation_id: operation, portal_user_id: @envelope['actor']['user_id'], native_user_id: @actor.id,
          kind: @kind, target_id: target_id, request_sha256: digest, result: result)
        result
      end
    end
  end
end
