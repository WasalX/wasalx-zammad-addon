# frozen_string_literal: true
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

require 'json'
require 'logger'
require 'minitest/autorun'
require 'ostruct'
require 'stringio'

class Object
  def blank?; respond_to?(:empty?) ? !!empty? : !self; end
  def present?; !blank?; end
  def presence; self if present?; end
end


class Time
  def self.zone = self
  def in_time_zone(_name) = self + (3 * 3600)
  def to_date = Date.new(year, month, day)
end

module Exceptions
  class Forbidden < StandardError; end
end

module ActiveSupport
  TimeZone = { 'Asia/Riyadh' => true }.freeze
end

module Rails
  def self.logger = @logger ||= Logger.new(StringIO.new)
end

module ActiveRecord
  class QueryCanceled < StandardError; end

  class Base
    class << self
      attr_accessor :results, :queries, :failure

      def transaction = yield
      def connection = self
      def execute(sql) = queries << sql
      def sanitize_sql_array(value) = value

      def select_all(value)
        raise failure if failure

        queries << value
        results.fetch(value.first, [])
      end
    end
  end
end

module Transaction
  def self.execute
    saved = Store.tables.transform_values { |rows| rows.map(&:dup) }
    yield
  rescue StandardError
    saved.each { |name, rows| Store.tables[name] = rows }
    raise
  end
end

module Store
  def self.tables = @tables ||= Hash.new { |hash, key| hash[key] = [] }
end

# Just enough of a relation for the exact calls that the package makes.
class Relation
  include Enumerable

  def initialize(model, rows) = (@model, @rows = model, rows)
  def each(&) = @rows.each(&)
  def lock = self
  def order(*) = self
  def includes(*) = self
  def joins(*) = self
  def distinct = self
  def index_by = @rows.to_h { |row| [yield(row), row] }
  def count = @rows.length
  def pluck(key) = @rows.map { |row| row.public_send(key) }
  def find_by(**query) = where(**query).first

  def where(text = nil, *, **query)
    return Relation.new(@model, []) if text || query.key?(:permissions)

    Relation.new(@model, @rows.select { |row| query.all? { |key, value| Array(value).map(&:to_s).include?(row.public_send(key).to_s) } })
  end

  def update_all(**changes) = @rows.each { |row| changes.each { |key, value| row[key] = value } }.length
end

class Record < OpenStruct
  class << self
    def rows = Store.tables[name]
    def all = Relation.new(self, rows)
    def where(...) = all.where(...)
    def joins(...) = all
    def lock = all
    def find_by(**query) = all.find_by(**query)
    def find(id) = find_by(id: id.to_i) || raise(KeyError)
    def connection = ActiveRecord::Base
    def find_or_initialize_by(**query) = find_by(**query) || new(**query, version: 0)

    def transaction(**)
      yield
    end

    def create!(**values)
      row = new(id: rows.length + 1, created_at: Time.now.utc, **values)
      yield row if block_given?
      rows << row
      row
    end
  end

  def reload = self
  def lock! = self
  def with_lock = yield
  def assign_attributes(values) = values.each { |key, value| self[key] = value }
  def update!(**values) = assign_attributes(values)
  def attributes = to_h.transform_keys(&:to_s)
  def save! = self.class.rows.include?(self) || self.class.rows << self
end

class Group < Record; end
class WasalxMembership < Record; end
class WasalxRatingSetting < Record; end
class WasalxAdminOperation < Record; end
class WasalxAvailability < Record
  def self.away_ids(ids) = where(user_id: ids, available: false).pluck(:user_id)
end

class WasalxRatingRequest < Record
  def self.create!(**values)
    raise 'duplicate close' if find_by(ticket_id: values[:ticket_id], close_key: values[:close_key])

    super
  end
end

class User < Record
  def permissions?(name) = name == 'ticket.agent' && agent != false
  def group_access?(_id, _access) = access != false
  def group_ids_access(_access) = groups || []
end

class Ticket < Record
  State = Class.new { def self.lookup(id:) = OpenStruct.new(state_type_id: id) }
  StateType = Class.new { def self.lookup(id:) = OpenStruct.new(name: id == 4 ? 'closed' : 'open') }

  class Article < Record
    def bind_wasalx_rating!(rating) = self.bound_rating = rating
    Type = Class.new { def self.lookup(name: nil, id: nil) = OpenStruct.new(id: 10, name: name || (id == 1 ? 'email' : 'other')) }
    Sender = Class.new { def self.lookup(name:) = OpenStruct.new(id: name == 'Customer' ? 2 : 1, name: name) }
  end
end

module UserInfo
  def self.with_user_id(id)
    @current = id
    yield
  end
end

class Setting
  def self.get(_name) = 'Asia/Riyadh'
end

module Wasalx
  class Client
    class TemporaryRequestFailed < StandardError; end
  end

  module ServiceIdentity
    LOGIN_PREFIX = 'tenant-automation-'
    def self.automation?(user) = user.machine == true
    def self.digest(value) = JSON.generate(value)
  end

  module MembershipAccess
    def self.allowed?(user) = user.member != false
  end

  module PortalDelegation
    UUID = /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i
  end

  class ReplyPreview
    class << self
      attr_accessor :failure, :calls, :result, :after_preview
    end
    def initialize(actor:) = @actor = actor

    def call(**input)
      raise self.class.failure if self.class.failure

      (self.class.calls ||= []) << input.merge(actor: @actor.id)
      self.class.after_preview&.call
      self.class.result
    end
  end
end

require_relative '../zammad-package/lib/wasalx/portal_reports'
require_relative '../zammad-package/lib/wasalx/portal_rating'
require_relative '../zammad-package/lib/wasalx/portal_availability'

module PortalFixture
  OPERATION = '10000000-0000-4000-8000-000000000009'
  CONNECTION = '20000000-0000-4000-8000-000000000001'

  def setup
    Store.tables.clear
    ActiveRecord::Base.queries = []
    ActiveRecord::Base.results = {
      Wasalx::PortalReports::CONVERSATIONS => [{ 'team_id' => nil, 'conversations' => 0, 'answered' => 0, 'first_reply' => nil }],
      Wasalx::PortalReports::CLOSE_TIME => [{ 'close' => nil }]
    }
    ActiveRecord::Base.failure = nil
    Wasalx::ReplyPreview.failure = nil
    Wasalx::ReplyPreview.calls = []
    @actor = User.create!(fullname: 'Amal Rahman', active: true, groups: [1, 2])
    @actor.id = 7
    @role = WasalxMembership.create!(portal_user_id: 'portal-7', portal_role: 'tenant_owner')
    Group.create!(name: 'Support', active: true)
    Group.create!(name: 'Billing', active: true)
    Group.create!(name: 'Private', active: true)
  end

  def call(service, operation, input = {}, authorizer: -> { @actor })
    envelope = { 'operation' => operation, 'input' => input, 'actor' => { 'user_id' => 'portal-7' } }
    service.new(actor: @actor, envelope: envelope, authorizer: authorizer).call
  end
end

class PortalReportsContract < Minitest::Test
  include PortalFixture

  REPORTS = Wasalx::PortalReports
  PERIOD = { 'from' => '2026-12-01', 'to' => '2026-12-02' }.freeze

  def report(input = PERIOD, **options) = call(REPORTS, 'REPORT_SUMMARY', input, **options)
  def binds = ActiveRecord::Base.queries.grep(Array).map(&:last)

  def test_reports_are_limited_to_reporting_roles_and_readable_teams
    %w[agent auditor].each do |role|
      @role.portal_role = role
      assert_raises(Exceptions::Forbidden) { report }
    end
    assert_empty binds
    %w[supervisor tenant_admin tenant_owner].each { |role| @role.portal_role = role; report }
    assert(binds.all? { |bind| bind[:group_ids] == [1, 2] && bind[:zone] == 'Asia/Riyadh' })
    ActiveRecord::Base.queries.clear
    report(PERIOD.merge('team_id' => '2'))
    assert(binds.all? { |bind| bind[:group_ids] == [2] })
    ActiveRecord::Base.queries.clear
    assert_raises(Exceptions::Forbidden) { report(PERIOD.merge('team_id' => '3')) }
    assert_empty binds
  end

  def test_period_is_validated_and_bounded_before_any_aggregate
    [{}, { 'from' => '2026-12-02', 'to' => '2026-12-01' }, { 'from' => '2026-01-01', 'to' => '2026-04-03' },
     { 'from' => '2026-02-30', 'to' => '2026-03-01' }, { 'from' => "2026-12-01'", 'to' => '2026-12-02' },
     PERIOD.merge('group_ids' => ['3'])].each { |input| assert_raises(ArgumentError) { report(input) } }
    assert_empty binds
    assert_equal 92, report({ 'from' => '2026-01-01', 'to' => '2026-04-02' }).fetch(:by_day).length
    limits = ActiveRecord::Base.queries.grep(/\ASET LOCAL statement_timeout = [0-9]+\z/)
    assert_operator limits.length, :>, binds.length, 'every aggregate is limited'
    assert(limits.all? { |sql| sql[/[0-9]+\z/].to_i.between?(1, 8000) })
  end

  def test_all_report_queries_share_one_time_budget
    now = 0
    REPORTS.define_method(:monotonic_ms) { (now += 3000) - 3000 }
    assert_raises(Wasalx::Client::TemporaryRequestFailed) { report }
    assert_operator binds.length, :<, 3
  ensure
    REPORTS.remove_method(:monotonic_ms)
  end

  def test_every_aggregate_keeps_team_scope_and_excludes_machines_and_the_question
    REPORTS.constants.each do |name|
      sql = REPORTS.const_get(name)
      next unless sql.is_a?(String) && sql.include?('SELECT') && !%i[MESSAGES].include?(name)

      assert_includes sql, 'IN (:group_ids)', name.to_s
    end
    assert_includes REPORTS::MESSAGES, 'NOT EXISTS (SELECT 1 FROM wasalx_rating_requests'
    %i[AGENT_REPLIES CLOSED_AGENTS].each { |name| assert_includes REPORTS.const_get(name), 'NOT IN (:machine_ids)' }
    assert_includes REPORTS::AGENT_REPLIES, "NOT LIKE '%wasalx_origin:%'"
  end

  def test_report_shape_fills_days_and_hides_machine_and_missing_people
    ActiveRecord::Base.results = {
      REPORTS::CONVERSATIONS => [{ 'team_id' => nil, 'conversations' => 3, 'answered' => 2, 'first_reply' => 450.4 },
                                 { 'team_id' => 1, 'conversations' => 3, 'answered' => 2, 'first_reply' => 450.4 }],
      REPORTS::CONVERSATION_DAYS => [{ 'day' => '2026-12-02', 'received' => 3, 'answered' => 2 }],
      REPORTS::CLOSED_TEAMS => [{ 'team_id' => 2, 'closed' => 1 }],
      REPORTS::CLOSED_DAYS => [{ 'day' => '2026-12-01', 'closed' => 1 }],
      REPORTS::CLOSED_AGENTS => [{ 'user_id' => 7, 'closed' => 1 }],
      REPORTS::CLOSE_TIME => [{ 'close' => nil }],
      REPORTS::FIRST_REPLY_TARGETS => [{ 'replies' => 2, 'within' => 1 }],
      REPORTS::TOP_TAGS => [{ 'name' => 'Prices', 'conversations' => 2 }, { 'name' => 'Billing', 'conversations' => 1 }],
      REPORTS::AGENT_REPLIES => [{ 'user_id' => 7, 'replies' => 4 }, { 'user_id' => 99, 'replies' => 9 }],
      REPORTS::RATINGS => [{ 'total' => 1, 'user_id' => nil, 'average' => '4.5', 'answers' => 2 },
                           { 'total' => 0, 'user_id' => 7, 'average' => '5.0', 'answers' => 1 },
                           { 'total' => 0, 'user_id' => 1, 'average' => '4.0', 'answers' => 1 }]
    }
    result = report
    assert_equal({ conversations: 3, answered: 2, closed: 1, first_reply_median_seconds: 450,
                   first_replies_with_target: 2, first_replies_within_target: 1, close_median_seconds: nil, rating_average: 4.5, rating_count: 2 }, result.fetch(:totals))
    assert_equal [{ date: '2026-12-01', received: 0, answered: 0, closed: 1 },
                  { date: '2026-12-02', received: 3, answered: 2, closed: 0 }], result.fetch(:by_day)
    assert_equal [{ id: '1', name: 'Support', conversations: 3, first_reply_median_seconds: 450, closed: 0 },
                  { id: '2', name: 'Billing', conversations: 0, first_reply_median_seconds: nil, closed: 1 }], result.fetch(:by_team)
    assert_equal [{ id: '7', name: 'Amal Rahman', replies: 4, closed: 1, rating_average: 5.0 }], result.fetch(:by_agent)
    assert_equal [{ name: 'Prices', conversations: 2 }, { name: 'Billing', conversations: 1 }], result.fetch(:top_tags)
  end

  def test_within_target_counts_only_first_replies_that_had_a_native_target
    assert_equal [0, 0], report.fetch(:totals).values_at(:first_replies_with_target, :first_replies_within_target)
    sql = REPORTS::FIRST_REPLY_TARGETS
    assert_includes sql, 'first_response_diff_in_min IS NOT NULL'
    assert_includes sql, 'first_response_diff_in_min >= 0'
    assert_match(/first_response_at\s+BETWEEN/, sql)
    ActiveRecord::Base.queries.clear
    ActiveRecord::Base.results = { REPORTS::ANSWERED_TODAY => [{ 'answered' => 0 }] }
    call(REPORTS, 'WAITING_SUMMARY')
    refute(ActiveRecord::Base.queries.grep(Array).any? { |query| [sql, REPORTS::TOP_TAGS].include?(query.first) },
           'the polled summary runs no report aggregate')
  end

  def test_tags_are_ticket_tags_of_conversations_received_in_the_period
    sql = REPORTS::TOP_TAGS
    assert_includes sql, REPORTS::MESSAGES
    assert_includes sql, "object.name = 'Ticket'"
    assert_includes sql, "sender.name = 'Customer'"
    assert_match(/LIMIT 5\s*\z/, sql)
  end

  def test_access_is_checked_again_and_a_slow_report_is_unavailable
    assert_raises(Exceptions::Forbidden) { report(authorizer: -> {}) }
    ActiveRecord::Base.failure = ActiveRecord::QueryCanceled.new
    assert_raises(Wasalx::Client::TemporaryRequestFailed) { report }
  end

  def test_waiting_summary_lists_every_active_readable_team
    @role.portal_role = 'agent'
    Ticket.create!(number: '10386', wasalx_connection_id: 'c', wasalx_bot_state: 'HUMAN', title: 'T', owner_id: 1,
                   customer: OpenStruct.new(fullname: 'Huda Nasser'), group: OpenStruct.new(name: 'Support'),
                   last_contact_customer_at: Time.utc(2026, 12, 24, 9))
    ActiveRecord::Base.results = {
      REPORTS::WAITING_TEAMS => [{ 'team_id' => 1, 'waiting' => 1, 'open' => 5, 'unassigned' => 2, 'longest' => '2026-12-24 09:00:00' }],
      REPORTS::WAITING_LONGEST => [{ 'id' => 1 }], REPORTS::ANSWERED_TODAY => [{ 'answered' => 18 }]
    }
    result = call(REPORTS, 'WAITING_SUMMARY')
    assert_equal({ waiting: 1, open: 5, unassigned: 2, answered_today: 18 }, result.fetch(:totals))
    assert_equal ['2026-12-24T09:00:00.000Z', nil], result.fetch(:teams).map { |team| team[:longest_wait_since] }
    assert_equal [{ id: '1', kind: 'private', ticket_number: '10386', name: 'Huda Nasser',
                    waiting_since: '2026-12-24T09:00:00.000Z', team: 'Support', owner: nil }], result.fetch(:longest)
    assert_raises(ArgumentError) { call(REPORTS, 'WAITING_SUMMARY', { 'team_id' => '3' }) }
  end

  def test_people_now_are_only_for_those_who_oversee_others
    User.create!(fullname: 'Layla Ahmed', active: true).id = 8
    WasalxAvailability.create!(user_id: 8, available: false)
    ActiveRecord::Base.results = {
      REPORTS::ANSWERED_TODAY => [{ 'answered' => 0 }],
      REPORTS::PEOPLE => [{ 'user_id' => 7, 'open' => 5, 'total' => 31 }, { 'user_id' => 8, 'open' => 0, 'total' => 31 },
                          { 'user_id' => 99, 'open' => 0, 'total' => 31 }]
    }
    %w[agent auditor].each do |role|
      @role.portal_role = role
      refute call(REPORTS, 'WAITING_SUMMARY').key?(:people), role
    end
    refute(ActiveRecord::Base.queries.grep(Array).any? { |sql, _| sql == REPORTS::PEOPLE })
    %w[supervisor tenant_admin tenant_owner].each do |role|
      @role.portal_role = role
      result = call(REPORTS, 'WAITING_SUMMARY')
      assert_equal [{ id: '7', name: 'Amal Rahman', available: true, open: 5 },
                    { id: '8', name: 'Layla Ahmed', available: false, open: 0 }], result.fetch(:people)
      assert_equal 31, result.fetch(:people_total)
    end
    asked = ActiveRecord::Base.queries.grep(Array).select { |sql, _| sql == REPORTS::PEOPLE }.map(&:last)
    assert(asked.all? { |bind| bind[:group_ids] == [1, 2] && bind[:machine_ids].include?(1) })
  end

  def test_people_now_are_bounded_active_people_who_can_own_a_conversation
    sql = REPORTS::PEOPLE
    assert_equal 3, sql.scan('group_id IN (:group_ids)').length
    assert_equal 2, sql.scan(".access = 'full'").length
    ['person.active', 'role.active', 'person.id NOT IN (:machine_ids)', "LIMIT #{REPORTS::MAXIMUM_PEOPLE}"].each do |rule|
      assert_includes sql, rule
    end
  end
end

class PortalRatingContract < Minitest::Test
  include PortalFixture

  RATING = Wasalx::PortalRating

  CLOSED = '2026-12-01T12:01:00.123456Z'
  EXPIRES = '2026-12-02T12:00:00.789Z'
  PREVIEW = { 'version' => 1, 'closed_at' => CLOSED }.freeze

  def setup
    super
    @now = Time.iso8601(CLOSED)
    Wasalx::ReplyPreview.after_preview = nil
    Wasalx::ReplyPreview.result = { 'rating' => { 'version' => 1, 'expires_at' => EXPIRES } }
  end

  def run
    Time.stub(:now, -> { @now || Time.utc(2026, 12, 1) }) { super }
  end

  def input(**changes)
    { 'operation_id' => OPERATION, 'expected_version' => '0', 'enabled' => true, 'question_en' => 'Rate us 1 to 5',
      'question_ar' => 'قيّمنا من 1 إلى 5', 'delay_minutes' => 0, 'team_ids' => [] }.merge(changes.transform_keys(&:to_s))
  end

  def save(**changes) = call(RATING, 'RATING_SAVE', input(**changes))

  def ticket(**changes)
    Ticket.create!(**{ state_id: 4, group_id: 1, customer_id: 8, owner_id: 7, updated_by_id: 7, first_response_at: Time.now,
                       wasalx_bot_conversation: 'true', wasalx_bot_state: 'HUMAN', wasalx_connection_id: CONNECTION,
                       wasalx_group_id: 'chat-1' }.merge(changes))
  end

  def closed(**changes)
    ticket(**changes).then { |row| [row, RATING.state_changed(row, closed: true, close_key: "ticket-state:#{row.id}:4:#{CLOSED}")] }
  end

  def answer(row, text: '٥', message: 'wamid.1', at: Time.now, article: 1, chat: 'chat-1')
    RATING.answer(ticket_id: row.id, article_id: article, connection_id: CONNECTION, chat_id: chat,
                  message_id: message, text: text, received_at: at.utc.strftime('%Y-%m-%dT%H:%M:%S.000Z'))
  end

  def test_rating_writes_are_registered_for_reauthentication_and_shared_receipts
    receipts = Wasalx::PortalSetupReceipts
    lookup = { 'operation_id' => OPERATION, 'kind' => 'RATING_SAVE' }
    assert receipts.privileged?('RATING_SAVE', {})
    assert receipts.privileged?('SETUP_RECEIPT', lookup.merge('cancel_if_missing' => true))
    refute receipts.privileged?('SETUP_RECEIPT', lookup)
    assert_equal({ state: 'UNKNOWN' }, call(receipts, 'SETUP_RECEIPT', lookup))
    WasalxMembership.rows.each { |row| row.portal_role = 'tenant_admin' }
    assert_raises(Exceptions::Forbidden) { call(receipts, 'SETUP_RECEIPT', lookup) }
    WasalxMembership.rows.each { |row| row.portal_role = 'tenant_owner' }
    assert_equal({ state: 'CANCELLED' }, call(receipts, 'SETUP_RECEIPT', lookup.merge('cancel_if_missing' => true)))
    WasalxAdminOperation.rows.first.result = { 'state' => 'CANCELLED' }
    assert_raises(RATING::Conflict) { save }
    assert_empty WasalxRatingSetting.rows
  end

  def test_settings_are_off_by_default_owner_only_versioned_and_replay_safe
    shown = call(RATING, 'RATING_SHOW')
    assert_equal [false, '0', true, 0, []], shown.values_at(:enabled, :version, :can_manage, :delay_minutes, :team_ids)
    %w[tenant_admin supervisor].each do |role|
      @role.portal_role = role
      refute call(RATING, 'RATING_SHOW')[:can_manage]
      assert_raises(Exceptions::Forbidden) { save }
    end
    @role.portal_role = 'agent'
    assert_raises(Exceptions::Forbidden) { call(RATING, 'RATING_SHOW') }
    @role.portal_role = 'tenant_owner'
    assert_equal({ state: 'APPLIED', version: '1' }, save)
    WasalxAdminOperation.rows.first.result = { 'state' => 'APPLIED', 'version' => '1' }
    assert_equal({ 'state' => 'APPLIED', 'version' => '1' }, save)
    assert_equal 1, WasalxAdminOperation.rows.length
    assert_raises(RATING::Conflict) { save(enabled: false) }
    assert_raises(RATING::Conflict) { save(operation_id: OPERATION.sub('9', '8').tr('1', '2')) }
    WasalxAdminOperation.rows.first.result = { 'state' => 'CANCELLED' }
    assert_raises(RATING::Conflict) { save }
  end

  def test_settings_reject_unknown_keys_and_unbounded_values
    [{ actor: 'x' }, { delay_minutes: 61 }, { delay_minutes: '5' }, { question_en: ' ' }, { question_ar: 'x' * 501 },
     { team_ids: ['99'] }, { team_ids: %w[1 1] }, { enabled: 'true' }].each do |change|
      assert_raises(ArgumentError, change.inspect) { save(**change) }
    end
    assert_empty WasalxRatingSetting.rows
  end

  def test_a_team_archived_after_it_was_chosen_does_not_block_later_changes
    save(team_ids: ['2'])
    Group.find(2).update!(active: false)
    assert_equal '2', save(operation_id: OPERATION.sub('9', '8'), expected_version: '1', enabled: false, team_ids: ['2'])[:version]
  end

  def test_only_enabled_private_human_cases_are_captured
    assert_nil closed.last
    save(team_ids: ['2'])
    assert_nil closed.last
    [{ wasalx_bot_state: 'BOT' }, { wasalx_bot_conversation: 'false' }, { wasalx_connection_id: nil }].each do |change|
      assert_nil closed(group_id: 2, **change).last, change.inspect
    end
    row, request = closed(group_id: 2)
    assert request
    assert_nil RATING.state_changed(row, closed: true, close_key: "ticket-state:#{row.id}:4:#{CLOSED}"), 'one row for one close'
    assert_equal 1, WasalxRatingRequest.rows.length
  end

  def test_question_is_stored_once_and_a_repeated_job_never_sends_again
    save
    row, request = closed
    Ticket::Article.create!(ticket_id: row.id, internal: false, sender_id: 2, body: 'شكرا')
    2.times { assert_equal 2, RATING.ask(request) }
    assert_equal 2, Ticket::Article.rows.length
    question = Ticket::Article.rows.last
    assert_equal ['قيّمنا من 1 إلى 5', 7, false], [question.body, question.created_by_id, question.internal]
    assert_equal 'ASKED', WasalxRatingRequest.rows.first.state
    question.preferences = { 'wasalx_delivery_state' => 'FAILED_TERMINAL' }
    assert_nil RATING.ask(request), 'a failed question must not hold the lifecycle'
    assert_equal 2, Ticket::Article.rows.length
  end

  def test_delayed_job_uses_original_close_and_server_deadline_in_both_languages
    save(delay_minutes: 60)
    ['Thanks', 'شكرا'].zip([:question_en, :question_ar]).each do |text, key|
      @now = Time.iso8601(CLOSED)
      row, request = closed
      Ticket::Article.create!(ticket_id: row.id, internal: false, sender_id: 2, body: text)
      @now = Time.iso8601(EXPIRES) - Rational(1, 1_000_000)
      id = RATING.ask(request)
      question = Ticket::Article.find(id)
      assert_equal input.fetch(key.to_s), question.body
      assert_equal PREVIEW, Wasalx::ReplyPreview.calls.last.fetch(:rating)
      assert_equal PREVIEW.merge('expires_at' => EXPIRES), question.bound_rating
      assert_equal id, RATING.ask(request)
      assert_equal EXPIRES, WasalxRatingRequest.find(request).delivery_window.fetch('expires_at')
    end
    assert_equal 2, Wasalx::ReplyPreview.calls.size
    [0, 1].each do |seconds|
      @now = Time.iso8601(CLOSED)
      _, request = closed
      @now = Time.iso8601(EXPIRES) + seconds
      2.times { assert_nil RATING.ask(request) }
      assert_equal 'SKIPPED', WasalxRatingRequest.find(request).state
    end
    assert_equal 4, Ticket::Article.rows.size
  end

  def test_delivery_window_migration_is_additive_and_repeatable
    require_relative '../zammad-package/db/addon/wasalx/202701010001_add_wasalx_rating_delivery_window'
    changes = []
    migration = Class.new
    migration.define_singleton_method(:column_exists?) { |table, column| changes.any? { |change| change.first(2) == [table, column] } }
    migration.define_singleton_method(:add_column) { |*args, **options| changes << [*args, options] }
    ActiveRecord.const_set(:Migration, migration)
    2.times { AddWasalxRatingDeliveryWindow.up }
    AddWasalxRatingDeliveryWindow.down
    assert_equal [[:wasalx_rating_requests, :delivery_window, :jsonb, { null: true }]], changes
  ensure
    ActiveRecord.send(:remove_const, :Migration)
  end

  def test_legacy_pending_request_gets_fresh_proof_but_a_reassigned_customer_is_skipped
    save
    _, legacy = closed
    WasalxRatingRequest.find(legacy).delivery_window = nil
    assert_equal 1, RATING.ask(legacy)
    assert_equal PREVIEW, Wasalx::ReplyPreview.calls.first.fetch(:rating)
    row, request = closed
    row.customer_id = 99
    assert_nil RATING.ask(request)
    assert_equal 1, Wasalx::ReplyPreview.calls.length
    assert_equal 1, Ticket::Article.rows.length
  end

  def test_only_one_job_can_commit_after_a_concurrent_preview
    save
    _, request = closed
    Wasalx::ReplyPreview.after_preview = lambda do
      Wasalx::ReplyPreview.after_preview = nil
      RATING.ask(request)
    end
    assert_equal 1, RATING.ask(request)
    assert_equal 2, Wasalx::ReplyPreview.calls.length
    assert_equal 1, Ticket::Article.rows.length
    assert_equal 'ASKED', WasalxRatingRequest.find(request).state
  end

  def test_unknown_or_malformed_proof_never_falls_back_to_an_agent_reply
    save
    [nil, {}, { 'text' => 'ordinary' }, { 'rating' => nil }, { 'rating' => { 'version' => 2, 'expires_at' => EXPIRES } },
     *[nil, 1, 'bad', EXPIRES.sub('.789', ''), EXPIRES.sub('Z', '+00:00'), '2026-02-31T12:00:00.789Z',
       '2026-12-03T12:00:00.789Z'].map { |value| { 'rating' => { 'version' => 1, 'expires_at' => value } } }].each do |response|
      Wasalx::ReplyPreview.result = response
      _, id = closed
      assert_nil RATING.ask(id), response.inspect
      assert_equal 'SKIPPED', WasalxRatingRequest.find(id).state
    end
    assert_empty Ticket::Article.rows
  end

  def test_bad_or_stale_close_key_cannot_be_reconstructed_from_other_timestamps
    save
    ['close-1', "ticket-state:99:4:#{CLOSED}", "ticket-state:3:2:#{CLOSED}", "ticket-state:4:4:#{CLOSED.sub('456Z', 'Z')}"].each do |key|
      _, id = closed
      WasalxRatingRequest.find(id).close_key = key
      assert_nil RATING.ask(id)
    end
    assert_empty Wasalx::ReplyPreview.calls
    assert_empty Ticket::Article.rows
  end

  def test_recheck_after_preview_catches_expiry_reopen_rebinding_and_new_customer_message
    save
    [->(_) { @now = Time.iso8601(EXPIRES) },
     ->(row) { RATING.state_changed(row, closed: false, close_key: 'open') },
     ->(row) { row.wasalx_group_id = 'changed' },
     ->(row) { row.wasalx_bot_state = 'BOT' },
     ->(row) { row.group_id = 2 },
     ->(_) { WasalxRatingSetting.rows.first.version += 1 },
     ->(row) { Ticket::Article.create!(ticket_id: row.id, internal: false, sender_id: 2, body: 'More') }].each do |change|
      @now = Time.iso8601(CLOSED)
      row, id = closed
      Wasalx::ReplyPreview.after_preview = -> { change.call(row) }
      assert_nil RATING.ask(id)
      refute_equal 'PENDING', WasalxRatingRequest.find(id).state
    end
    assert_equal ['More'], Ticket::Article.rows.map(&:body)
  end

  def test_closed_window_unanswered_case_and_lost_access_skip_for_good
    save
    Wasalx::ReplyPreview.failure = RuntimeError.new('window closed')
    _, request = closed
    assert_nil RATING.ask(request)
    Wasalx::ReplyPreview.failure = nil
    assert_nil RATING.ask(request)
    _, unanswered = closed(first_response_at: nil)
    assert_nil RATING.ask(unanswered)
    @actor.access = false
    _, denied = closed
    assert_nil RATING.ask(denied)
    assert_equal %w[SKIPPED SKIPPED SKIPPED], WasalxRatingRequest.rows.map(&:state)
    assert_empty Ticket::Article.rows
  end

  def test_reopened_case_is_never_asked_and_a_failed_capture_never_blocks_the_close
    save
    row, request = closed
    assert_nil RATING.state_changed(row, closed: false, close_key: 'open')
    row.state_id = 2
    assert_nil RATING.ask(request)
    assert_equal 'EXPIRED', WasalxRatingRequest.rows.first.state
    WasalxRatingSetting.stub(:find_by, ->(**) { raise 'storage' }) { assert_nil closed.last }
  end

  def test_answer_accepts_one_exact_number_once_within_a_day_of_the_question
    assert_equal [1, 5, 3, 5, nil, nil, nil, nil],
                 ['1', ' ٥ ', "۳\n", '5', '6', '0', '55', '5!'].map { |text| RATING.score(text) }
    save
    row, request = closed
    RATING.ask(request)
    now = Time.now
    refute answer(row, article: 9)
    refute answer(row, chat: 'other')
    refute answer(row, at: now + (24 * 3600) + 60)
    refute answer(row, at: now - 60)
    assert_raises(ArgumentError) { answer(row, text: 'thanks') }
    assert answer(row)
    assert answer(row), 'the same message keeps its result'
    refute answer(row, message: 'wamid.2', text: '1')
    stored = WasalxRatingRequest.rows.first
    assert_equal ['ANSWERED', 5], [stored.state, stored.score]
    refute_includes stored.answer_sha256, 'wamid'
    assert_equal 4, row.state_id
    assert_equal 1, Ticket::Article.rows.length
    assert_equal [%w[state score asked_at answered_at].sort], RATING.export(row.id).map { |item| item.keys.sort }
  end

  def test_reopen_identifies_only_the_committed_question_for_settlement
    save
    row, request = closed
    intent = '91000000-0000-4000-8000-000000000001'
    create = Ticket::Article.method(:create!)
    reserved = lambda do |**values, &block|
      create.call(**values, preferences: { 'wasalx_native_reply_intent_id' => intent }, &block)
    end
    id = Ticket::Article.stub(:create!, reserved) { RATING.ask(request) }
    assert_equal 1, id
    assert_equal({ 'connection_id' => CONNECTION, 'group_id' => row.wasalx_group_id, 'actor_id' => 7, 'intent_id' => intent },
                 WasalxRatingRequest.find(request).delivery_window.fetch('reservation'))
    assert_equal id, RATING.state_changed(row, closed: false, close_key: 'open')
    assert_nil RATING.state_changed(row, closed: false, close_key: 'open')
    assert_equal 'EXPIRED', WasalxRatingRequest.find(request).state
    assert_nil RATING.ask(request)
  end

  def test_answer_after_a_reopen_belongs_to_the_conversation
    save
    row, request = closed
    RATING.ask(request)
    row.state_id = 2
    refute answer(row)
  end

  def test_worker_rating_parameters_never_reach_the_request_log
    config = Struct.new(:filter_parameters).new([])
    Rails.define_singleton_method(:application) { Struct.new(:config).new(config) }
    load File.expand_path('../zammad-package/config/initializers/wasalx_portal_privacy.rb', __dir__)
    filtered = ->(key) { config.filter_parameters.any? { |filter| filter.is_a?(Regexp) ? filter.match?(key) : key.include?(filter.to_s) } }
    assert(%w[chat_id message_id text message mentions q title input].all?(&filtered))
    assert(%w[ticket_id article_id connection_id received_at context group_id message_ids].none?(&filtered))
  ensure
    Rails.singleton_class.remove_method(:application) if Rails.respond_to?(:application)
  end
end
