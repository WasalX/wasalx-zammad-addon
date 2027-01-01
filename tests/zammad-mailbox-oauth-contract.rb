# frozen_string_literal: true
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

require 'minitest/autorun'
require 'net/smtp'
require 'timeout'
require 'ostruct'
require_relative '../zammad-package/lib/wasalx/portal_mailbox_administration'

module ActiveSupport
  module Concern
    def included(&block); end
  end
end
require_relative '../zammad-package/lib/wasalx/service_identity'
require_relative '../zammad-package/lib/wasalx/required_smtp_tls'

# Run the real pinned drivers and Mail session with a synthetic Rails surface
# and local IMAP/SMTP doubles. No network access or real mailbox is needed.
$LOAD_PATH.unshift(ENV.fetch('WASALX_TEST_NATIVE_ROOT'))
require 'mail/network/delivery_methods/smtp'
require 'mail/network/delivery_methods/smtp_connection'

class Integer
  def seconds = self
  def minutes = self * 60
  alias minute minutes
end

class Array
  def exclude?(value) = !include?(value)
end

class Object
  def blank? = respond_to?(:empty?) ? empty? : !self
  def present? = !blank?
  def presence = (self if present?)
end

class Hash
  def deep_stringify_keys
    transform_keys(&:to_s).transform_values { |value| value.is_a?(Hash) ? value.deep_stringify_keys : value }
  end
end

module ActiveModel; end
module ActiveModel::Type
  class Boolean
    def cast(value) = value
  end
end

module Certificate; end
module Certificate::ApplySSLCertificates
  def self.ensure_fresh_ssl_context = true
end

module Rails
  def self.logger = self
  def self.info(message) = (@messages ||= []) << message
  def self.error(message) = info(message)
  def self.messages = @messages
end

module Setting
  def self.get(key)
    { 'fqdn' => 'desk.example.test', 'system_bcc' => 'archive@example.test' }[key]
  end
end

class EmailAddressValidation
  def initialize(*) = nil
  def valid? = true
end

module Mail::Utilities
  def self.blank?(value) = value.blank?
end

class Channel
  module Driver; end
  class EmailParser
    class MessageValidator
      def initialize(*) = nil
      def fresh_verify_message? = false
      def already_imported?(*) = false
      def too_large? = false
    end
  end
  module EmailHelper
    def prepare_idn_outbound(attributes) = attributes
  end

  module EmailBuild
    def self.build(attributes, _notification) = Message.new(attributes)

    class Message
      attr_reader :attributes

      def initialize(attributes) = @attributes = attributes
      def delivery_method(method = nil, options = {})
        method = Mail::SMTP if method == :smtp
        @delivery_method = method.new(options) if method
        @delivery_method
      end

      def deliver
        delivery_method.deliver!(self)
        self
      end

      def from = Array(attributes[:from])
      def smtp_envelope_from = attributes.fetch(:return_path, from.first)
      def smtp_envelope_to = attributes.fetch(:to)
      def encoded = 'synthetic message'
    end
  end

  class << self
    attr_accessor :row
    def find(id) = (row if id == row.id)
    def uncached = yield
  end
end

class Group
  class << self
    attr_accessor :row

    def find_by!(**criteria)
      raise unless criteria.all? { |key, value| row.public_send(key) == value }

      row
    end

    def where(**criteria)
      find_by!(**criteria)
      self
    end

    def pick(key) = row.public_send(key)
    def order(*) = self
    def limit(*) = self
    def pluck(*keys) = [keys.map { |key| row.public_send(key) }]
  end
end
class EmailAddress < Group; end

%w[base_email_inbound base_email_outbound smtp imap].each do |file|
  require "app/models/channel/driver/#{file}"
end
Channel::Driver::Smtp.prepend(Wasalx::RequiredSmtpTLS)
require_relative '../zammad-package/app/models/wasalx/mailbox_oauth'
require_relative '../zammad-package/app/models/wasalx/mailbox_oauth_imap'
require_relative '../zammad-package/app/models/wasalx/mailbox_oauth_smtp'

class MailboxOauthContractTest < Minitest::Test
  Oauth = Wasalx::MailboxOauth
  TOKEN = 'synthetic-transient-token'
  ADDRESS = 'team@example.test'
  NOW = Time.utc(2027, 1, 1)
  HOSTS = {
    'google_workspace' => %w[imap.gmail.com smtp.gmail.com],
    'microsoft_365' => %w[outlook.office365.com smtp.office365.com]
  }.freeze

  def setup
    Rails.messages&.clear
    ENV['WASALX_TENANT_ID'] = '10000000-0000-4000-8000-000000000001'
    ENV['WASALX_ZAMMAD_INSTANCE_ID'] = '10000000-0000-4000-8000-000000000002'
    ENV['WASALX_SERVICE_JWT_SECRET'] = 'synthetic-test-key'
    ENV['WASALX_MAIL_ALLOWED_HOSTS'] = HOSTS.values.flatten.join(',')
    @bindings = []
    @broker = lambda do |binding|
      @bindings << binding
      { 'binding' => binding.dup, 'expires_at' => NOW.to_i * 1000 + 60_000, 'access_token' => TOKEN }
    end
    configure('google_workspace')
  end

  def configure(provider)
    Group.row = OpenStruct.new(id: 8, email_address_id: 20, active: true)
    EmailAddress.row = OpenStruct.new(id: 20, email: ADDRESS, channel_id: 9, name: 'Team', active: true)
    @channel = Channel.row = OpenStruct.new(id: 9, group_id: 8, active: true, area: 'Email::Account',
      preferences: { 'wasalx_mail_revision' => 1, 'wasalx_mail_verification' => { 'state' => 'VERIFIED' } },
      options: Oauth.options(provider, ADDRESS))
    @channel.preferences['wasalx_mail_verification']['version'] = version
    @inbound = @channel.options.dig(:inbound, :options)
    @outbound = @channel.options.dig(:outbound, :options)
    @attributes = { from: ADDRESS, to: 'recipient@example.test' }
  end

  def version = Wasalx::PortalMailboxAdministration.version(@channel)
  def imap = Wasalx::MailboxOauthImap.new(channel: @channel, broker: @broker)
  def smtp = Wasalx::MailboxOauthSmtp.new(channel: @channel, broker: @broker)

  def assert_denied(&block)
    error = assert_raises(Oauth::Unavailable) { Time.stub(:now, NOW, &block) }
    assert_nil error.cause
    refute_includes error.full_message, TOKEN
  end

  def expected_binding(protocol, provider)
    { 'tenant_id' => ENV.fetch('WASALX_TENANT_ID'), 'instance_id' => ENV.fetch('WASALX_ZAMMAD_INSTANCE_ID'),
      'team_id' => '8', 'mailbox_id' => '9', 'mailbox_address' => ADDRESS, 'provider' => provider,
      'configuration_revision' => version, 'protocol' => protocol }
  end

  def test_pinned_imap_fetch_uses_only_transient_xoauth2_over_verified_tls
    HOSTS.each do |provider, (host, _)|
      configure(provider)
      original = Marshal.dump(@channel.options)
      driver = imap
      events = []
      socket = Object.new
      socket.define_singleton_method(:authenticate) { |*args| events << args }
      socket.define_singleton_method(:select) { |folder| events << folder }
      socket.define_singleton_method(:capabilities) { [] }
      socket.define_singleton_method(:search) { |filter| events << filter; [] }
      socket.define_singleton_method(:disconnect) { events << :closed }
      connect = ->(*args) { events << args; socket }
      Time.stub(:now, NOW) do
        Net::IMAP.stub(:new, connect) do
          assert_equal({ result: 'ok', fetched: 0, notice: '' }, driver.fetch(@inbound, @channel))
        end
      end
      assert_equal [[host, { port: 993, ssl: true }], ['XOAUTH2', ADDRESS, TOKEN],
                    'INBOX', %w[NOT SEEN], :closed], events
      assert_equal expected_binding('imap', provider), @bindings.last
      assert_equal original, Marshal.dump(@channel.options)
      refute driver.instance_variable_get(:@options).key?(:user)
      refute_includes driver.instance_variable_get(:@options).inspect, TOKEN
      refute_includes Rails.messages.inspect, TOKEN
      refute_includes Rails.messages.inspect, ADDRESS
    end
  end

  def fetch_one_message(driver, timeout: nil, &process)
    driver.define_singleton_method(:process, &process)
    socket = Object.new
    socket.define_singleton_method(:authenticate) { |*| }
    socket.define_singleton_method(:select) { |_| }
    socket.define_singleton_method(:capabilities) { [] }
    socket.define_singleton_method(:search) { |_| [1] }
    socket.define_singleton_method(:fetch) do |_id, fields|
      if fields == 'RFC822'
        raise Timeout::Error, 'body timeout' if timeout == :body

        [OpenStruct.new(attr: { 'RFC822' => 'synthetic message' })]
      else
        [OpenStruct.new(attr: { 'RFC822.SIZE' => 17, 'FLAGS' => [] })]
      end
    end
    socket.define_singleton_method(:store) do |*|
      raise Timeout::Error, 'flag timeout' if timeout == :flags
    end
    socket.define_singleton_method(:disconnect) {}
    Net::IMAP.stub(:new, socket) { driver.fetch(@inbound, @channel) }
  end

  def test_native_processing_uses_the_row_authorized_after_the_broker_call
    Channel.row = @channel.dup
    broker = @broker
    @broker = lambda do |binding|
      Channel.row = Channel.row.dup
      broker.call(binding)
    end
    driver = imap
    @channel.group_id = 99
    processed = []
    result = Time.stub(:now, NOW) { fetch_one_message(driver) { |channel, *| processed << channel } }
    assert_equal 1, result.fetch(:fetched)
    assert_equal [8], processed.map(&:group_id)
    assert_same Channel.row, processed.first
    assert_equal '8', @bindings.fetch(0).fetch('team_id')
    assert_equal 99, @channel.group_id
  end

  def test_native_body_timeout_log_omits_mailbox_identity
    assert_denied { fetch_one_message(imap, timeout: :body) { flunk 'unexpected processing' } }
    assert_match(/Unable to fetch email .*body timeout/, Rails.messages.last)
    refute_includes Rails.messages.inspect, ADDRESS
    refute_includes Rails.messages.inspect, TOKEN
  end

  def test_native_flag_timeout_log_omits_mailbox_identity
    processed = []
    assert_denied { fetch_one_message(imap, timeout: :flags) { |_, body, _| processed << body } }
    assert_equal ['synthetic message'], processed
    assert_match(/Unable to set \+FLAGS .*flag timeout/, Rails.messages.last)
    refute_includes Rails.messages.inspect, ADDRESS
    refute_includes Rails.messages.inspect, TOKEN
  end

  def test_native_smtp_preserves_bcc_and_delivers_once_without_exposing_token_to_mail
    HOSTS.each do |provider, (_, host)|
      configure(provider)
      original = version
      events = []
      socket = smtp_socket(events)
      connect = ->(*args) { events << args; socket }
      mail = Time.stub(:now, NOW) do
        Net::SMTP.stub(:new, connect) { smtp.deliver(@outbound, @attributes) }
      end
      assert_equal [[host, 587], OpenSSL::SSL::VERIFY_PEER, ['desk.example.test', ADDRESS, TOKEN, :xoauth2],
                    ['synthetic message', ADDRESS, ['recipient@example.test']]], events
      assert_equal 'archive@example.test', mail.attributes.fetch(:bcc)
      assert_equal expected_binding('smtp', provider), @bindings.last
      assert @bindings.last.frozen?
      assert @bindings.last.values.all?(&:frozen?)
      assert_equal original, version
      refute_includes @channel.options.inspect, TOKEN
      refute_includes mail.inspect, TOKEN
      assert_nil mail.delivery_method.settings[:password]
      assert_nil mail.delivery_method.instance_variable_get(:@mailbox)
    end
  end

  def smtp_socket(events)
    socket = Object.new
    socket.define_singleton_method(:disable_tls) {}
    socket.define_singleton_method(:enable_starttls) { |context| events << context.verify_mode }
    socket.define_singleton_method(:open_timeout=) { |_seconds| }
    socket.define_singleton_method(:read_timeout=) { |_seconds| }
    socket.define_singleton_method(:start) { |*args, &block| events << args; block.call(self) }
    socket.define_singleton_method(:sendmail) { |*args| events << args }
    socket
  end

  def test_existing_password_profile_and_configuration_version_are_unchanged
    inbound = @inbound.merge(password: 'synthetic-imap')
    outbound = @outbound.merge(password: 'synthetic-smtp', authentication: 'plain')
    @channel.options = { inbound: { adapter: 'imap', options: inbound },
                         outbound: { adapter: 'smtp', options: outbound } }
    admin = Wasalx::PortalMailboxAdministration
    admin.assert_transport!(@channel)
    assert_equal admin.digest([9, 8, 20, @channel.options.deep_stringify_keys, [[20, ADDRESS, 'Team', true]], 1]),
                 version
    assert_denied { smtp }
    events = []
    socket = Object.new
    socket.define_singleton_method(:login) { |*args| events << args }
    socket.define_singleton_method(:select) { |_folder| }
    socket.define_singleton_method(:capabilities) { [] }
    socket.define_singleton_method(:search) { |_| [] }
    socket.define_singleton_method(:disconnect) {}
    Net::IMAP.stub(:new, socket) { Channel::Driver::Imap.new.fetch(inbound, @channel) }
    Net::SMTP.stub(:new, smtp_socket(events)) do
      Channel::Driver::Smtp.new.deliver(outbound, @attributes)
    end
    assert_equal [[ADDRESS, 'synthetic-imap'], OpenSSL::SSL::VERIFY_PEER,
                  ['desk.example.test', ADDRESS, 'synthetic-smtp', 'plain'],
                  ['synthetic message', ADDRESS, ['recipient@example.test']]], events
    assert_empty @bindings
  end

  def test_no_registration_or_password_fallback
    refute Channel::Driver.const_defined?(:WasalxOauthImap, false)
    refute Channel::Driver.const_defined?(:WasalxOauthSmtp, false)
    refute Wasalx::PortalMailboxAdministration.editable?(@channel)
    assert_raises(ArgumentError) { Wasalx::PortalMailboxAdministration.assert_transport!(@channel) }
    assert_raises(ArgumentError) { Wasalx::MailboxOauthSmtp.new }
    assert_raises(ArgumentError) { Wasalx::MailboxOauthImap.new }
    assert_denied { imap.verify_transport(@inbound, 'untrusted-marker') }
    assert_denied { imap.check_configuration(@inbound) }
    assert_denied { imap.fetch(@inbound, @channel.dup) }
    assert_denied { smtp.deliver(@outbound, @attributes, true) }
    assert_denied { smtp.deliver(@outbound, @attributes.merge(from: 'other@example.test')) }
    assert_denied { smtp.deliver(@outbound, @attributes.merge(return_path: 'other@example.test')) }
    assert_empty @bindings
  end

  def test_disallows_partial_settings_native_refresh_credentials_and_transport_overrides
    ENV['WASALX_MAIL_ALLOWED_HOSTS'] += ',other.example.test'
    [{ user: 'other@example.test' }, { host: 'other.example.test' }, { port: 25 }, { ssl_verify: false },
     { password: TOKEN }, { auth_type: 'LOGIN' }, { authentication: 'plain' }].each do |override|
      assert_denied { smtp.deliver(@outbound.merge(override), @attributes) }
      assert_denied { imap.fetch(@inbound.merge(override), @channel) }
    end
    assert_denied { smtp.deliver(@outbound.merge(wasalx_require_starttls: false), @attributes) }
    assert_denied { imap.fetch(@inbound.merge(keep_on_server: false), @channel) }
    assert_denied { imap.fetch(@inbound.merge(ssl: 'off'), @channel) }
    assert_denied { Net::IMAP.stub(:debug, true) { imap.fetch(@inbound, @channel) } }
    @channel.options[:auth] = { type: 'XOAUTH2' }
    assert_denied { smtp }
    @channel.options.delete(:auth)
    @inbound[:password] = TOKEN
    assert_denied { smtp }
    @inbound.delete(:password)
    @channel.options[:wasalx_oauth_provider] = 'unknown'
    assert_denied { imap }
    assert_empty @bindings
  end

  def test_inactive_or_rebound_channel_group_address_and_instance_fail_before_broker
    [
      -> { @channel.active = false }, -> { @channel.area = 'Email::Notification' },
      -> { @channel.preferences['wasalx_mail_verification']['version'] = 'stale' },
      -> { @channel.preferences.clear }, -> { @channel.preferences['wasalx_mail_revision'] += 1 },
      -> { Group.row.active = false }, -> { Group.row.email_address_id = 50 },
      -> { EmailAddress.row.channel_id = 5 }, -> { EmailAddress.row.active = false },
      -> { EmailAddress.row.email = 'other@example.test' },
      -> { ENV['WASALX_ZAMMAD_INSTANCE_ID'] = ENV.fetch('WASALX_TENANT_ID') },
      -> { ENV.delete('WASALX_TENANT_ID') },
      -> { ENV['WASALX_MAIL_ALLOWED_HOSTS'] = 'smtp.gmail.com' }
    ].each do |change|
      setup
      driver = smtp
      change.call
      assert_denied { driver.deliver(@outbound, @attributes) }
      assert_empty @bindings
    end
  end

  def test_rejects_each_mismatched_broker_dimension_and_malformed_or_stale_grants
    valid = @broker.call(expected_binding('smtp', 'google_workspace'))
    responses = valid.fetch('binding').keys.map do |key|
      valid.merge('binding' => valid.fetch('binding').merge(key => 'other'))
    end
    responses.concat([nil, [], {}, valid.except('binding'), valid.merge('refresh_token' => TOKEN)])
    ['', "one\x01two", "one\ntwo", 'a' * 32_769, nil, 1].each do |token|
      responses << valid.merge('access_token' => token)
    end
    [NOW.to_i, NOW.to_i * 1000, NOW.to_i * 1000 + 86_400_001, 'later', nil].each do |expiry|
      responses << valid.merge('expires_at' => expiry)
    end
    connections = 0
    Net::SMTP.stub(:new, ->(*) { connections += 1; raise }) do
      responses.each do |response|
        @broker = ->(_) { response }
        assert_denied { smtp.deliver(@outbound, @attributes.dup) }
      end
      @broker = nil
      assert_denied { smtp.deliver(@outbound, @attributes) }
    end
    assert_equal 0, connections
  end

  def test_rechecks_after_broker_and_drops_exception_details
    valid = @broker
    @broker = lambda do |binding|
      @channel.active = false
      valid.call(binding)
    end
    connections = 0
    Net::IMAP.stub(:new, ->(*) { connections += 1; raise }) do
      assert_denied { imap.fetch(@inbound, @channel) }
      assert_equal 1, @bindings.size
      @channel.active = true
      @broker = ->(_) { raise TOKEN }
      assert_denied { imap.fetch(@inbound, @channel) }
    end
    assert_equal 0, connections
  end

  def test_no_resend_or_credential_disclosure_after_ambiguous_smtp_error
    sent = 0
    socket = smtp_socket([])
    socket.define_singleton_method(:sendmail) { |*| sent += 1; raise TOKEN }
    Net::SMTP.stub(:new, socket) { assert_denied { smtp.deliver(@outbound, @attributes) } }
    assert_equal 1, sent
    assert_equal 1, @bindings.size
    refute_includes @channel.inspect, TOKEN
  end

  def test_imap_authentication_error_disconnects_without_retaining_or_logging_credentials
    closed = 0
    socket = Object.new
    socket.define_singleton_method(:authenticate) { |*| raise TOKEN }
    socket.define_singleton_method(:disconnect) { closed += 1 }
    driver = imap
    Net::IMAP.stub(:new, socket) { assert_denied { driver.fetch(@inbound, @channel) } }
    assert_equal 1, closed
    assert_nil driver.instance_variable_get(:@imap)
    refute driver.instance_variable_get(:@options).key?(:user)
    refute_includes driver.instance_variable_get(:@options).inspect, TOKEN
    refute_includes Rails.messages.inspect, TOKEN
  end
end
