# frozen_string_literal: true
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

class Wasalx::MailboxOauthImap < Channel::Driver::Imap
  def initialize(channel:, broker:)
    super()
    @bound_channel = channel
    @mailbox = Wasalx::MailboxOauth.protect do
      Wasalx::MailboxOauth.new(channel: channel, broker: broker, protocol: 'imap')
    end
  end

  def fetch(options, channel)
    Wasalx::MailboxOauth.protect do
      raise ArgumentError unless channel.equal?(@bound_channel)

      # BaseEmailInbound keeps @options during message processing.
      super(@mailbox.transport(options), channel)
    ensure
      disconnect
    end
  end

  def disconnect
    super
  ensure
    @imap = nil
  end

  # A draft probe needs the separate, actor-bound verification job.
  def verify_transport(*)
    raise Wasalx::MailboxOauth::Unavailable
  end

  private

  def setup_connection(options, check: false)
    Wasalx::MailboxOauth.protect do
      raise ArgumentError if check || Net::IMAP.debug

      connection = @mailbox.transport(options)
      @mailbox.authenticate do |token|
        super(connection.merge(auth_type: 'XOAUTH2', password: token))
      end
    end
  end

  # Native setup logging includes the mailbox address and folder.
  def setup_connection_server_log(_settings); end
end
