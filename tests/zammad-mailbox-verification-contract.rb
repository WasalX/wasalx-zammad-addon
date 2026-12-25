# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require 'minitest/autorun'
require 'time'
require_relative '../zammad-package/lib/wasalx/mailbox_verification'

module ActiveRecord
  class ActiveRecordError < StandardError; end
end

module Transaction
  def self.execute = yield
end

module UserInfo
  def self.with_user_id(_id) = yield
end

module Delayed
  module Job
    class << self
      attr_accessor :jobs

      def enqueue(job, **options) = jobs << [job, options]
    end
  end
end

class EmailAddress
  Address = Struct.new(:email)
  def self.find_by!(**) = Address.new('owned@example.test')
end

class Channel
  Row = Struct.new(:id, :preferences) do
    def active = false
    def save! = true
    def options = { outbound: { options: {} }, inbound: { options: {} } }
  end

  class << self
    attr_accessor :row

    def lock = self
    def find(_id) = row
    def find_by(id:) = row
  end

  module Driver
    class Imap
      class << self
        attr_accessor :results, :checks
      end

      def verify_transport(*)
        self.class.checks += 1
        { result: self.class.results.shift || 'verify not ok' }
      end

      def disconnect = nil
    end
  end
end

module Wasalx
  module PortalMailboxAdministration
    def self.assert_transport!(_channel) = true
    def self.version(_channel) = 'v1'
  end

  class MailboxVerificationSmtp
    class << self
      attr_accessor :sent
    end

    def deliver(*) = self.class.sent += 1
  end
end

class Hash
  def deep_dup = Marshal.load(Marshal.dump(self))
end

class MailboxVerificationContractTest < Minitest::Test
  BINDING = { 'operation_id' => 'operation-1' }.freeze

  # Membership and the control API are covered elsewhere; the shipped state machine runs as is.
  class Verification < Wasalx::MailboxVerification
    def bound_actor! = Struct.new(:id).new(9)
    def sleep(*) = raise('a background worker must not wait')
  end

  def setup
    Delayed::Job.jobs = []
    Wasalx::MailboxVerificationSmtp.sent = 0
    Channel::Driver::Imap.results = []
    Channel::Driver::Imap.checks = 0
    Time.define_singleton_method(:current) { Time.utc(2026, 12, 25, 10) }
    Channel.row = Channel::Row.new(1, { 'wasalx_mail_verification' => {
                                     'state' => 'QUEUED', 'operation_id' => 'operation-1', 'binding' => BINDING, 'version' => 'v1'
                                   } })
  end

  def teardown = Time.singleton_class.remove_method(:current)

  def state = Channel.row.preferences.dig('wasalx_mail_verification', 'state')

  def test_mail_that_arrived_verifies_in_the_first_job
    Channel::Driver::Imap.results = ['ok']
    Verification.new(1, 'v1', BINDING).perform_locked
    assert_equal ['VERIFIED', 1, []], [state, Wasalx::MailboxVerificationSmtp.sent, Delayed::Job.jobs]
  end

  def test_late_mail_is_checked_by_later_jobs_without_sending_again
    Channel::Driver::Imap.results = ['verify not ok', 'ok']
    Verification.new(1, 'v1', BINDING).perform_locked
    assert_equal 'AWAITING', state
    job, options = Delayed::Job.jobs.shift
    assert_equal [1, { queue: 'default', run_at: Time.current + 5 }], [job.checks, options]
    job.perform_locked
    assert_equal ['VERIFIED', 1, []], [state, Wasalx::MailboxVerificationSmtp.sent, Delayed::Job.jobs]
  end

  def test_missing_mail_ends_unconfirmed_after_a_bounded_number_of_checks
    job = Verification.new(1, 'v1', BINDING)
    while job
      job.perform_locked
      job, = Delayed::Job.jobs.shift
    end
    assert_equal ['UNKNOWN', 9, 1], [state, Channel::Driver::Imap.checks, Wasalx::MailboxVerificationSmtp.sent]
  end
end
