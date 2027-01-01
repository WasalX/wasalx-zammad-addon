# frozen_string_literal: true
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

require_relative '../../../lib/wasalx/portal_delegation'

module Wasalx
  # No default broker, no credential in the channel and no native refresh_xoauth2!.
  # Only a trusted server caller can construct a driver for an authorized channel.
  class MailboxOauth
    class Unavailable < StandardError; end

    # XOAUTH2 bearer audiences are fixed. An operator allowlist can only narrow these.
    HOSTS = {
      'google_workspace' => %w[imap.gmail.com smtp.gmail.com].freeze,
      'microsoft_365' => %w[outlook.office365.com smtp.office365.com].freeze
    }.freeze

    ADAPTERS = { inbound: 'wasalx_oauth_imap', outbound: 'wasalx_oauth_smtp' }.freeze

    def self.profile?(settings)
      settings.key?(:wasalx_oauth_provider) || ADAPTERS.any? do |direction, adapter|
        settings[direction].is_a?(Hash) && settings[direction][:adapter] == adapter
      end
    end

    def self.options(provider, address)
      imap, smtp = HOSTS.fetch(provider)
      {
        wasalx_oauth_provider: provider,
        inbound: {
          adapter: ADAPTERS.fetch(:inbound),
          options: { host: imap, port: 993, user: address, ssl: 'on', ssl_verify: true,
                     keep_on_server: true, folder: 'INBOX' }
        },
        outbound: {
          adapter: ADAPTERS.fetch(:outbound),
          options: { host: smtp, port: 587, user: address, ssl: false, ssl_verify: true,
                     openssl_verify_mode: 'peer', enable_starttls_auto: false, wasalx_require_starttls: true }
        }
      }
    end

    def self.allowed?(provider, address)
      HOSTS.key?(provider) && PortalMailboxAdministration.hosts_allowed?(*HOSTS.fetch(provider)) &&
        address.is_a?(String) && address.bytesize.between?(3, 255) &&
        address.match?(/\A[^[:space:][:cntrl:]<>@]+@[^[:space:][:cntrl:]<>@]+\z/)
    end

    # Enrollment, projection and the broker must agree on the entire credential-free profile.
    def self.provider_for(settings, address)
      provider = settings[:wasalx_oauth_provider]
      return unless allowed?(provider, address)
      return unless settings.deep_stringify_keys.eql?(options(provider, address).deep_stringify_keys)

      provider
    end

    def self.protect
      yield
    rescue StandardError
      # Native exceptions (including their causes) can end up in channel logs.
      raise Unavailable, 'Mailbox authentication or transport unavailable', cause: nil
    end

    def initialize(channel:, broker:, protocol:)
      raise Unavailable unless broker.respond_to?(:call)

      @broker = broker
      @protocol = protocol
      @channel_id = channel.id
      @binding = binding_for(channel)
    end

    def transport(options)
      direction = { 'imap' => :inbound, 'smtp' => :outbound }.fetch(@protocol)
      expected = self.class.options(@binding.fetch('provider'), @binding.fetch('mailbox_address'))
                           .fetch(direction).fetch(:options)
      raise Unavailable unless expected.deep_stringify_keys == options.deep_stringify_keys

      expected
    end

    def authenticate
      authorized_channel!
      result = @broker.call(@binding)
      raise Unavailable unless result.is_a?(Hash) && result.keys.sort == %w[access_token binding expires_at] &&
                               result['binding'] == @binding

      token = result.fetch('access_token')
      expires = result.fetch('expires_at')
      raise Unavailable unless token.is_a?(String) && token.bytesize.between?(1, 32_768) &&
                               token.match?(/\A[!-~]+\z/) && expires.is_a?(Integer)

      channel = authorized_channel!
      now = (Time.now.to_r * 1000).to_i
      raise Unavailable unless expires > now && expires <= now + 86_400_000

      yield token, channel
    end

    private

    def authorized_channel!
      # A request-scoped Active Record query cache must not hide a pause or
      # sender change while the broker was obtaining a credential.
      Channel.uncached do
        channel = Channel.find(@channel_id)
        raise Unavailable unless binding_for(channel) == @binding

        channel
      end
    end

    def binding_for(channel)
      raise Unavailable unless channel.area == 'Email::Account' && channel.active == true &&
                               channel.preferences.dig('wasalx_mail_verification', 'state') == 'VERIFIED'

      # Use the same rows for sender authorization and versioning. A second
      # address would make this single-account binding ambiguous.
      sender = Group.where(id: channel.group_id, active: true).pick(:email_address_id)
      addresses = PortalMailboxAdministration.address_rows(channel, limit: 2)
      address_id, address, _name, active = addresses.first
      raise Unavailable unless sender && addresses.one? && address_id == sender && active == true
      provider = self.class.provider_for(channel.options, address)
      raise Unavailable unless provider

      tenant = ENV.fetch('WASALX_TENANT_ID')
      instance = ENV.fetch('WASALX_ZAMMAD_INSTANCE_ID')
      raise Unavailable unless [tenant, instance].all? { |id| PortalDelegation::UUID.match?(id) }
      raise Unavailable unless [channel.id, channel.group_id].all? { |id| id.to_s.match?(/\A[1-9][0-9]{0,15}\z/) }

      revision = PortalMailboxAdministration.version_for(channel, sender, addresses)
      raise Unavailable unless channel.preferences.dig('wasalx_mail_verification', 'version') == revision

      {
        'tenant_id' => tenant, 'instance_id' => instance,
        'mailbox_id' => channel.id.to_s, 'team_id' => channel.group_id.to_s,
        'configuration_revision' => revision,
        'mailbox_address' => address, 'provider' => provider, 'protocol' => @protocol
      }.transform_values { |value| value.dup.freeze }.freeze
    end
  end
end
