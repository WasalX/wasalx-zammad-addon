# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require 'minitest/autorun'
require 'ostruct'
require 'json'
require_relative '../zammad-package/app/models/wasalx/mailbox_oauth'
require_relative '../zammad-package/lib/wasalx/mailbox_address_draft'

module ActiveRecord
  class ActiveRecordError < StandardError; end
  class RecordNotFound < ActiveRecordError; end
  class StatementInvalid < ActiveRecordError; end
  class RecordInvalid < ActiveRecordError; end
end

module Exceptions
  class Forbidden < StandardError; end
end

class Object
  def blank?; respond_to?(:empty?) ? empty? : !self; end
  def present?; !blank?; end
  def presence; self if present?; end
end

class Hash
  def deep_dup; Marshal.load(Marshal.dump(self)); end

  def deep_stringify_keys
    transform_keys(&:to_s).transform_values { |value| value.is_a?(Hash) ? value.deep_stringify_keys : value }
  end
end

class String
  def blank?; strip.empty?; end
end

module Wasalx
  module ServiceIdentity
    def self.canonical(value); value; end
  end
end

module StorageFixture
  class << self
    attr_accessor :rows, :receipts, :error, :depth, :rollbacks, :mailbox, :testing, :jobs, :addresses, :team
  end
end

module Transaction
  def self.execute
    snapshot = [StorageFixture.rows.dup, StorageFixture.receipts.dup]
    StorageFixture.depth += 1
    begin
      yield
    rescue StandardError
      StorageFixture.rows, StorageFixture.receipts = snapshot
      StorageFixture.rollbacks += 1
      raise
    ensure
      StorageFixture.depth -= 1
    end
  end
end

class StorageRelation < Array
  def where = self
  def not(**criteria) = self.class.new(reject { |row| criteria.all? { |key, value| row.public_send(key) == value } })
  def exists? = any?
  def order(key) = self.class.new(sort_by(&key))
  def limit(count) = first(count)
  def pluck(*keys) = map { |row| keys.map { |key| row.public_send(key) } }
  def pick(key) = first&.public_send(key)
end

class Group
  def self.lock = self
  def self.find(id)
    raise ActiveRecord::RecordNotFound unless id == StorageFixture.team.id

    StorageFixture.team
  end

  def self.where(id:)
    StorageRelation.new(Array(id).include?(StorageFixture.team.id) ? [StorageFixture.team] : [])
  end
end

class EmailAddress < OpenStruct
  prepend Wasalx::MailboxAddressDraft

  def self.where(*conditions, channel_id: nil)
    rows = StorageFixture.addresses
    if conditions.empty?
      StorageRelation.new(rows.select { |row| Array(channel_id).include?(row.channel_id) })
    else
      raise unless conditions.first == 'lower(email) = ?'

      StorageRelation.new(rows.select { |row| row.email.downcase == conditions.last })
    end
  end

  def update!(**values)
    values.each { |key, value| public_send("#{key}=", value) }
    unless id
      self.id = 20
      StorageFixture.addresses << self
    end
    update_email_address_id
  end

  def update_email_address_id = raise('draft must suppress native primary sender assignment')
end

class Channel
  attr_accessor :id, :group_id, :preferences, :options, :active, :group, :updated_by_id

  def lock!; self; end

  def self.where(area:)
    raise unless area == 'Email::Account'

    StorageRelation.new([StorageFixture.mailbox].compact)
  end

  def self.find_by(id:) = (StorageFixture.mailbox if StorageFixture.mailbox&.id == id)

  def self.find_by!(id:, area:)
    mailbox = StorageFixture.mailbox
    raise ActiveRecord::RecordNotFound unless mailbox&.id == id && area == 'Email::Account'

    mailbox
  end

  def self.connection
    @connection ||= Object.new.tap do |value|
      value.define_singleton_method(:execute) { |_sql| nil }
      value.define_singleton_method(:select_value) { |sql| sql.include?('pg_try_advisory_xact_lock') ? !StorageFixture.testing : raise(sql) }
    end
  end

  def initialize(active: false, **)
    @preferences = {}
    @active = active
  end

  def assign_attributes(**values)
    values.each { |key, value| public_send("#{key}=", value) }
  end

  def save!
    raise 'storage failure must occur inside native transaction' unless StorageFixture.depth.positive?

    StorageFixture.rows << options
    raise StorageFixture.error if StorageFixture.error

    self.id ||= 1
    self.group_id = group.id
    StorageFixture.mailbox = self
  end
end

class WasalxAdminOperation
  def self.find_by(operation_id:)
    row = StorageFixture.receipts.find { |entry| entry[:operation_id] == operation_id }
    OpenStruct.new(row.merge(result: row[:result].deep_stringify_keys)) if row
  end

  def self.create!(**values); StorageFixture.receipts << values; end
end

require_relative '../zammad-package/lib/wasalx/portal_mailbox_administration'
require_relative '../zammad-package/lib/wasalx/mailbox_verification'

module Delayed
  module Job
    def self.enqueue(job, **options) = StorageFixture.jobs << [job, options]
  end
end

class MailboxStorageContractTest < Minitest::Test
  def setup
    StorageFixture.rows = []
    StorageFixture.receipts = []
    StorageFixture.mailbox = StorageFixture.error = nil
    StorageFixture.addresses = []
    StorageFixture.team = OpenStruct.new(id: 1, name: 'Support', active: true, email_address_id: nil)
    StorageFixture.testing = false
    StorageFixture.jobs = []
    StorageFixture.depth = StorageFixture.rollbacks = 0
    @prior = ENV.values_at('WASALX_MAIL_ALLOWED_HOSTS', 'WASALX_SERVICE_JWT_SECRET')
    ENV['WASALX_MAIL_ALLOWED_HOSTS'] = 'mail.fixture.test'
    ENV['WASALX_SERVICE_JWT_SECRET'] = 'synthetic-storage-fixture-hmac'
    @actor = OpenStruct.new(id: 9)
    @actor.define_singleton_method(:reload) { self }
    @actor.define_singleton_method(:permissions!) { |_permission| true }
    @operation = '10000000-0000-4000-8000-000000000001'
    @envelope = {
      'actor' => { 'user_id' => 'owner-fixture' },
      'operation' => 'MAILBOX_CREATE',
      'input' => {
        'operation_id' => @operation,
        'config' => {
          'email' => 'owned@example.test', 'name' => 'Synthetic mailbox', 'team_id' => '1',
          'inbound' => {
            'host' => 'mail.fixture.test', 'port' => 993, 'user' => 'owned', 'folder' => 'INBOX', 'security' => 'TLS'
          },
          'outbound' => { 'host' => 'mail.fixture.test', 'port' => 587, 'user' => 'owned', 'security' => 'STARTTLS' }
        },
        'credentials' => { 'inbound' => 'SyntheticCredential', 'outbound' => 'SyntheticCredential' }
      }
    }
  end

  def teardown
    %w[WASALX_MAIL_ALLOWED_HOSTS WASALX_SERVICE_JWT_SECRET].zip(@prior) { |key, value|
      value ? ENV[key] = value : ENV.delete(key)
    }
  end

  def invoke(envelope = @envelope)
    Wasalx::PortalMailboxAdministration.new(actor: @actor, envelope: envelope, authorizer: -> { @actor }).call
  end

  def oauth(provider = 'google_workspace')
    config = @envelope['input']['config'].slice('email', 'team_id', 'name').merge('oauth_provider' => provider)
    @envelope.merge('input' => { 'operation_id' => @operation, 'config' => config })
  end

  def show
    invoke(@envelope.merge('operation' => 'MAILBOX_SHOW', 'input' => { 'mailbox_id' => '1' }))
  end

  def list
    Wasalx::PortalMail.stub(:review, { ready: true }) do
      invoke(@envelope.merge('operation' => 'MAILBOX_LIST', 'input' => {})).fetch(:items)
    end
  end

  def mailbox_change(kind, extra = {})
    input = { 'operation_id' => @operation.succ, 'mailbox_id' => '1', 'expected_version' => show.fetch(:version) }
    @envelope.merge('operation' => kind, 'input' => input.merge(extra))
  end

  def allow_providers
    ENV['WASALX_MAIL_ALLOWED_HOSTS'] = 'mail.fixture.test,imap.gmail.com,smtp.gmail.com,outlook.office365.com,smtp.office365.com'
  end

  def test_google_draft_and_receipt_are_idempotent_and_grant_nothing
    allow_providers
    request = oauth
    request['input']['config']['email'] = ' Owned@Example.test '
    assert_equal({ state: 'APPLIED', mailbox_id: '1' }, invoke(request))
    assert_equal({ 'state' => 'APPLIED', 'mailbox_id' => '1' }, invoke(request))
    receipt = invoke(@envelope.merge('operation' => 'MAILBOX_RECEIPT',
                                     'input' => { 'kind' => 'MAILBOX_CREATE', 'operation_id' => @operation }))
    assert_equal({ 'state' => 'APPLIED', 'mailbox_id' => '1' }, receipt)
    assert_equal 1, StorageFixture.receipts.size
    assert_equal 1, StorageFixture.addresses.size
    assert_equal [Wasalx::MailboxOauth.options('google_workspace', 'owned@example.test')], StorageFixture.rows
    assert_nil StorageFixture.team.email_address_id
    assert_empty StorageFixture.jobs
    row = show
    assert_equal [row], list
    status = invoke(@envelope.merge('operation' => 'MAILBOX_VERIFY_STATUS', 'input' => { 'mailbox_id' => '1' }))
    assert_equal row.except(:oauth_provider), status
    assert_equal ['google_workspace', false, false, false, false, 'NOT_VERIFIED'],
                 row.values_at(:oauth_provider, :editable, :inbound_credential_configured,
                               :outbound_credential_configured, :active, :verification)
    assert_equal ['owned@example.test', '1', 'Synthetic mailbox'], row[:config].values_at(:email, :team_id, :name)
    assert_match(/\A[0-9a-f]{64}\z/, row[:version])
    assert_equal Wasalx::PortalMailboxAdministration.version(StorageFixture.mailbox), row[:version]
    assert_raises(Wasalx::PortalMailboxAdministration::Conflict) { invoke(oauth('microsoft_365')) }
    assert_equal 1, StorageFixture.rows.size
  end

  def test_microsoft_draft_preserves_primary_sender_and_cannot_use_password_operations
    allow_providers
    StorageFixture.team.email_address_id = 42
    invoke(oauth('microsoft_365'))
    assert_equal 42, StorageFixture.team.email_address_id
    assert_equal 'microsoft_365', show.fetch(:oauth_provider)
    assert_equal [show], list
    version = show.fetch(:version)
    StorageFixture.mailbox.preferences['wasalx_mail_verification'] = { 'state' => 'VERIFIED', 'version' => version }
    assert_equal version, show.fetch(:version)
    Wasalx::PortalMail.stub(:review, { ready: true }) do
      %w[MAILBOX_VERIFY_START MAILBOX_VERIFY_RECHECK MAILBOX_ACTIVATE].each do |kind|
        assert_raises(ArgumentError) { invoke(mailbox_change(kind)) }
      end
    end
    assert_raises(Exceptions::Forbidden) do
      invoke(mailbox_change('MAILBOX_SAVE', @envelope['input'].except('operation_id')))
    end
    refute StorageFixture.mailbox.active
    assert_empty StorageFixture.jobs
    assert_equal 42, StorageFixture.team.email_address_id
    StorageFixture.team.email_address_id = 43
    refute_equal version, show.fetch(:version)
  end

  def test_enrollment_requires_explicit_provider_only_active_managed_team_and_both_hosts
    ENV['WASALX_MAIL_ALLOWED_HOSTS'] = 'imap.gmail.com'
    assert_raises(ArgumentError) { invoke(oauth) }
    allow_providers
    [nil, '', 'Google', 1, ['google_workspace']].each { |value| assert_raises(ArgumentError) { invoke(oauth(value)) } }
    [{ 'email' => "#{'x' * 245}@example.test" }, { 'email' => 'bad user@example.test' }, { 'team_id' => '0' },
     { 'inbound' => {} }, { 'outbound' => {} }, { 'access_token' => 'synthetic' }].each do |override|
      request = oauth
      request['input']['config'].merge!(override)
      assert_raises(ArgumentError) { invoke(request) }
    end
    [{}, { 'inbound' => 'synthetic' }].each do |credentials|
      request = oauth
      request['input']['credentials'] = credentials
      assert_raises(ArgumentError) { invoke(request) }
    end
    StorageFixture.team.active = false
    assert_raises(ArgumentError) { invoke(oauth) }
    StorageFixture.team.active = true
    %w[admin.group admin.channel_email].each do |denied|
      @actor.stub(:permissions!, ->(permission) { raise Exceptions::Forbidden if denied == permission }) do
        assert_raises(Exceptions::Forbidden) { invoke(oauth) }
      end
    end
    assert_empty StorageFixture.rows
    assert_empty StorageFixture.receipts
  end

  def test_password_mailbox_is_unchanged_and_cannot_be_converted_or_duplicated
    allow_providers
    invoke
    row = show
    assert_equal [row], list
    refute row.key?(:oauth_provider)
    assert_equal [true, true, true], row.values_at(:editable, :inbound_credential_configured, :outbound_credential_configured)
    assert_equal @envelope['input']['config'], row[:config].deep_stringify_keys
    refute_includes JSON.generate([row, StorageFixture.receipts]), 'SyntheticCredential'
    request = oauth
    request['input']['operation_id'] = @operation.succ
    request['input']['config']['email'] = 'OWNED@EXAMPLE.TEST'
    assert_raises(Wasalx::PortalMailboxAdministration::Conflict) { invoke(request) }
    assert_raises(ArgumentError) { invoke(mailbox_change('MAILBOX_SAVE', request['input'])) }
    assert_equal row, show
    assert_equal 1, StorageFixture.rows.size
    assert_equal 1, StorageFixture.receipts.size
  end

  def test_mixed_list_binds_each_marker_to_its_own_address_and_version
    allow_providers
    invoke(oauth)
    original = show
    second = Channel.new
    second.id = 2
    second.group_id = 1
    second.options = Wasalx::MailboxOauth.options('microsoft_365', 'second@example.test')
    StorageFixture.addresses << EmailAddress.new(id: 21, channel_id: 2, email: 'second@example.test', active: true)
    channels = StorageRelation.new([second, StorageFixture.mailbox])
    Channel.stub(:where, channels) do
      first, last = list
      assert_equal original, first
      assert_equal 'microsoft_365', last.fetch(:oauth_provider)
      assert_equal 'second@example.test', last[:config][:email]
      assert_equal Wasalx::PortalMailboxAdministration.version(second), last[:version]
      StorageFixture.addresses.last.email = 'owned@example.test'
      refute list.last.key?(:oauth_provider)
      assert_equal original, list.first
    end
  end

  def test_account_reuse_is_rejected_even_when_the_password_sender_is_an_alias
    allow_providers
    @envelope['input']['config']['inbound'].merge!('host' => 'imap.gmail.com', 'user' => 'owned@example.test')
    @envelope['input']['config']['email'] = 'alias@example.test'
    invoke
    row = show
    request = oauth
    request['input']['operation_id'] = @operation.succ
    request['input']['config']['email'] = 'owned@example.test'
    assert_raises(Wasalx::PortalMailboxAdministration::Conflict) { invoke(request) }
    assert_equal row, show
    assert_equal 1, StorageFixture.addresses.size
  end

  %w[google_workspace microsoft_365].each do |provider|
    %w[password oauth].each do |first|
      define_method("test_#{provider}_rejects_aliased_inbox_with_#{first}_first") do
        allow_providers
        draft = oauth(provider)
        draft['input']['operation_id'] = @operation.succ
        config = @envelope['input']['config']
        config['email'] = 'alias@example.test'
        config['inbound'].merge!('host' => Wasalx::MailboxOauth::HOSTS.fetch(provider).first,
                                 'user' => 'Owned@Example.TEST', 'folder' => 'Inbox')
        initial, duplicate = first == 'password' ? [@envelope, draft] : [draft, @envelope]
        assert_equal 'APPLIED', invoke(initial).fetch(:state)
        original = show
        assert_raises(Wasalx::PortalMailboxAdministration::Conflict) { invoke(duplicate) }
        assert_equal original, show
        assert_equal 1, StorageFixture.rows.size
        assert_equal 1, StorageFixture.addresses.size
        assert_equal [initial['input']['operation_id']], StorageFixture.receipts.map { |row| row[:operation_id] }
      end
    end
  end

  def test_native_inbox_default_and_host_case_cannot_hide_an_existing_account
    allow_providers
    draft = oauth
    draft['input']['operation_id'] = @operation.succ
    @envelope['input']['config']['email'] = 'alias@example.test'
    @envelope['input']['config']['inbound'].merge!('host' => 'imap.gmail.com', 'user' => 'owned@example.test')
    invoke
    inbound = StorageFixture.mailbox.options.dig(:inbound, :options)
    inbound[:host] = 'IMAP.GMAIL.COM'
    inbound.delete(:folder)
    assert_raises(Wasalx::PortalMailboxAdministration::Conflict) { invoke(draft) }
    assert_equal 1, StorageFixture.receipts.size
  end

  def test_alias_can_fetch_a_different_folder_on_the_same_provider_account
    allow_providers
    invoke(oauth)
    @envelope['input']['operation_id'] = @operation.succ
    @envelope['input']['config']['email'] = 'alias@example.test'
    @envelope['input']['config']['inbound'].merge!('host' => 'imap.gmail.com', 'user' => 'owned@example.test',
                                                  'folder' => 'Inbox/Support')
    assert_equal 'APPLIED', invoke.fetch(:state)
    assert_equal ['INBOX', 'Inbox/Support'], StorageFixture.rows.map { |row| row.dig(:inbound, :options, :folder) }
    assert_equal 2, StorageFixture.receipts.size
  end

  { 'folder' => 'support', 'user' => 'OWNED' }.each do |key, value|
    define_method("test_password_mailboxes_preserve_case_sensitive_#{key}") do
      config = @envelope['input']['config']
      config['inbound']['folder'] = 'Support'
      invoke
      @envelope['input']['operation_id'] = @operation.succ
      config['email'] = 'alias@example.test'
      config['inbound'][key] = value
      assert_equal 'APPLIED', invoke.fetch(:state)
      assert_equal 2, StorageFixture.receipts.size
    end
  end

  def test_marker_requires_exact_paired_profile_address_and_active_team
    allow_providers
    invoke(oauth)
    mailbox = StorageFixture.mailbox
    original = mailbox.options
    [
      ->(options) { options.delete(:wasalx_oauth_provider); options[:inbound][:options][:user] = 'synthetic-token' },
      ->(options) { options.delete(:wasalx_oauth_provider); options[:inbound] = 'synthetic-token' },
      ->(options) { options[:wasalx_oauth_provider] = 'microsoft_365' },
      ->(options) { options[:wasalx_oauth_provider] = 'synthetic-token' },
      ->(options) { options[:auth] = { access_token: 'synthetic-token' } },
      ->(options) { options[:inbound][:options][:password] = 'synthetic-token' },
      ->(options) { options[:inbound][:options][:user] = 'synthetic-token' },
      ->(options) { options[:inbound][:options][:port] = 993.0 },
      ->(options) { options[:outbound][:options][:ssl_verify] = false },
      ->(options) { options[:outbound][:adapter] = 'smtp' },
      ->(options) { options[:outbound] = 'synthetic-token' }
    ].each do |tamper|
      mailbox.options = original.deep_dup
      tamper.call(mailbox.options)
      row = show
      assert_equal [row], list
      refute row.key?(:oauth_provider)
      refute row.fetch(:editable)
      refute_includes JSON.generate(row), 'synthetic-token'
    end
    mailbox.options = original
    address = StorageFixture.addresses.first
    StorageFixture.addresses << address.dup
    refute show.key?(:oauth_provider)
    StorageFixture.addresses.pop
    address.active = false
    refute show.key?(:oauth_provider)
    address.active = true
    address.email = 'different@example.test'
    refute show.key?(:oauth_provider)
    address.email = 'owned@example.test'
    StorageFixture.team.active = false
    refute show.key?(:oauth_provider)
    StorageFixture.team.active = true
    ENV.delete('WASALX_MAIL_ALLOWED_HOSTS')
    refute show.key?(:oauth_provider)
  end

  def test_mailbox_show_exposes_checked_at_only_when_verified
    checked_at = '2026-11-28T23:30:00.123456Z'
    verification = { 'state' => 'VERIFIED', 'checked_at' => checked_at }
    StorageFixture.mailbox = OpenStruct.new(
      id: 1, group_id: 1, active: false, options: {}, preferences: { 'wasalx_mail_verification' => verification }
    )
    envelope = @envelope.merge('operation' => 'MAILBOX_SHOW', 'input' => { 'mailbox_id' => '1' })

    assert_equal checked_at, invoke(envelope)[:verification_completed_at]

    verification['state'] = 'UNKNOWN'
    assert_nil invoke(envelope).fetch(:verification_completed_at)
  end

  def test_real_mutation_boundary_rolls_back_and_redacts_storage_errors_without_terminal_proof
    [ActiveRecord::StatementInvalid, ActiveRecord::RecordInvalid].each do |error_class|
      StorageFixture.error = error_class.new('SyntheticCredential in native database detail')
      error = assert_raises(Wasalx::PortalMailboxAdministration::StorageError) { invoke }
      assert_equal 'Mailbox storage unavailable', error.message
      assert_nil error.cause
      assert_equal 0, StorageFixture.depth
      assert_empty StorageFixture.rows
      assert_empty StorageFixture.receipts
      assert_operator StorageFixture.rollbacks, :>, 0
      result = invoke(
        @envelope.merge(
          'operation' => 'MAILBOX_RECEIPT',
          'input' => {
            'operation_id' => @operation, 'kind' => 'MAILBOX_CREATE', 'cancel_if_missing' => false
          }
        )
      )
      assert_equal({ state: 'UNKNOWN' }, result)
      assert_empty StorageFixture.receipts
    end
  end

  def test_changes_answer_at_once_while_a_mailbox_test_is_running
    StorageFixture.testing = true
    envelope = @envelope.merge('operation' => 'MAILBOX_PAUSE',
      'input' => { 'operation_id' => @operation, 'mailbox_id' => '1', 'expected_version' => 'a' * 64 })
    assert_raises(Wasalx::PortalMailboxAdministration::Conflict) { invoke(envelope) }
    assert_empty StorageFixture.receipts
  end

  # Runs a save up to the database write, which this fixture always refuses.
  def save_mailbox(credentials: {}, inbound: {}, outbound: {})
    StorageFixture.error = ActiveRecord::StatementInvalid.new('stop at the write')
    mailbox = Channel.new
    mailbox.id = mailbox.group_id = 1
    mailbox.options = {
      inbound: { adapter: 'imap', options: { host: 'Mail.fixture.test', port: 993, user: 'owned', password: 'SavedInbound',
                                             folder: 'INBOX', ssl: 'on', ssl_verify: true } },
      outbound: { adapter: 'smtp', options: { host: 'mail.fixture.test', port: 587, user: 'owned', password: 'SavedOutbound',
                                              ssl: false, ssl_verify: true, wasalx_require_starttls: true } }
    }
    StorageFixture.mailbox = mailbox
    config = @envelope['input']['config'].deep_dup
    config['inbound'].merge!(inbound)
    config['outbound'].merge!(outbound)
    input = { 'operation_id' => @operation, 'mailbox_id' => '1', 'config' => config, 'credentials' => credentials,
              'expected_version' => Wasalx::PortalMailboxAdministration.version(mailbox) }
    error = assert_raises(StandardError) { invoke(@envelope.merge('operation' => 'MAILBOX_SAVE', 'input' => input)) }
    [error.class, mailbox.options.dig(:inbound, :options, :password), mailbox.options.dig(:outbound, :options, :password)]
  end

  def test_saved_passwords_stay_with_the_same_account_on_the_same_server
    reached_write = Wasalx::PortalMailboxAdministration::StorageError
    ENV['WASALX_MAIL_ALLOWED_HOSTS'] = 'mail.fixture.test,other.fixture.test'
    assert_equal [reached_write, 'SavedInbound', 'SavedOutbound'], save_mailbox
    assert_equal [reached_write, 'SavedInbound', 'SavedOutbound'],
                 save_mailbox(inbound: { 'port' => 143, 'security' => 'STARTTLS', 'folder' => 'Support' })

    %w[inbound outbound].each do |direction|
      other = direction == 'inbound' ? 'outbound' : 'inbound'
      [{ 'host' => 'other.fixture.test' }, { 'user' => 'someone-else' }, { 'user' => 'OWNED' }].each do |change|
        assert_equal [ArgumentError, 'SavedInbound', 'SavedOutbound'], save_mailbox(direction.to_sym => change)
        assert_equal ArgumentError, save_mailbox(direction.to_sym => change, credentials: { other => 'New' }).first
        saved = { 'inbound' => 'SavedInbound', 'outbound' => 'SavedOutbound' }.merge(direction => 'New')
        assert_equal [reached_write, saved['inbound'], saved['outbound']],
                     save_mailbox(direction.to_sym => change, credentials: { direction => 'New' })
      end
    end
    assert_empty StorageFixture.receipts
  end

  def test_record_not_found_keeps_native_semantics_after_rollback
    StorageFixture.error = ActiveRecord::RecordNotFound.new('Missing native row')
    raised = assert_raises(ActiveRecord::RecordNotFound) { invoke }
    assert_same StorageFixture.error, raised
    assert_equal 0, StorageFixture.depth
    assert_equal 1, StorageFixture.rollbacks
    assert_empty StorageFixture.rows
    assert_empty StorageFixture.receipts
  end
end
