# frozen_string_literal: true
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

class Wasalx::MailboxOauthSmtp < Channel::Driver::Smtp
  def initialize(channel:, broker:)
    super()
    @mailbox = Wasalx::MailboxOauth.protect do
      Wasalx::MailboxOauth.new(channel: channel, broker: broker, protocol: 'smtp')
    end
  end

  def deliver(options, attributes, notification = false)
    Wasalx::MailboxOauth.protect do
      raise ArgumentError unless notification == false

      super(@mailbox.transport(options), attributes, notification)
    end
  end

  private

  def deliver_mail(attributes, notification, method, params)
    raise ArgumentError unless method == :smtp && params[:enable_starttls] == :always &&
                               params[:openssl_verify_mode] == 'peer' && !params[:ssl]

    super(attributes, notification, Session, params.merge(mailbox: @mailbox))
  end

  # Mail returns the message with its delivery method and settings attached.
  # Keep the token out of both, including during interceptors and observers.
  class Session < Mail::SMTP
    def initialize(options)
      @mailbox = options.fetch(:mailbox)
      super(options.except(:mailbox, :password))
      @transport = settings.freeze
    end

    def deliver!(mail)
      raise ArgumentError unless settings.equal?(@transport) && mail.from == [settings.fetch(:user_name)] &&
                                 mail.smtp_envelope_from == settings.fetch(:user_name)

      super
    ensure
      @mailbox = nil
    end

    private

    def start_smtp_session(&block)
      @mailbox.authenticate do |token|
        build_smtp_session.start(settings[:domain], settings[:user_name], token, :xoauth2, &block)
      end
    end
  end
end
