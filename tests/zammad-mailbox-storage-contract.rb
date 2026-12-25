# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require 'minitest/autorun'
require 'ostruct'
require 'json'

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

  module PortalDelegation
    UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i
  end
end

module StorageFixture
  class << self
    attr_accessor :rows, :receipts, :error, :depth, :rollbacks, :mailbox, :testing, :jobs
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

class EmptyStorageRelation
  def where(*); self; end
  def not(*); self; end
  def any?; false; end
  def exists?; false; end
  def order(*); self; end
  def first; nil; end
  def pluck(*); []; end
  def pick(*); nil; end
end

class Group
  def self.lock; self; end
  def self.find(*); OpenStruct.new(id: 1, active: true); end
  def self.find_by(**); nil; end
  def self.where(*); EmptyStorageRelation.new; end
end

class EmailAddress
  def self.where(*); EmptyStorageRelation.new; end
end

class Channel
  attr_accessor :id, :group_id, :preferences, :options, :active, :group, :updated_by_id

  def lock!; self; end

  def self.where(*); EmptyStorageRelation.new; end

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

  def initialize(**)
    @preferences = {}
    @active = false
  end

  def assign_attributes(**values)
    values.each { |key, value| public_send("#{key}=", value) }
  end

  def save!
    raise 'storage failure must occur inside native transaction' unless StorageFixture.depth.positive?

    StorageFixture.rows << options
    raise StorageFixture.error
  end
end

class WasalxAdminOperation
  def self.find_by(operation_id:)
    StorageFixture.receipts.find { |row| row[:operation_id] == operation_id }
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
    StorageFixture.mailbox = nil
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
