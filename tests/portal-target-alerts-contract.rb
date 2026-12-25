# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require 'json'
require 'minitest/autorun'
require 'ostruct'
require 'time'

class Object
  def present? = !(respond_to?(:empty?) ? empty? : !self)
end

module ActiveSupport
  module Concern
    def included(_base = nil, &) = nil
  end
end

module Rails
  Log = Struct.new(:lines) { def warn(line) = lines << line }
  def self.logger = @logger ||= Log.new([])
end

module ActiveRecord
  class QueryCanceled < StandardError; end
  class RecordNotUnique < StandardError; end

  # The queries are checked by their values; the rows follow the same rules as the SQL.
  class Base
    class << self
      attr_accessor :queries

      def connection = self
      def sanitize_sql_array(value) = value

      def select_values(value)
        sql, binds = value
        queries << value
        return ended(binds) if sql == Wasalx::TargetAlerts::ENDED

        Ticket.rows.select do |ticket|
          ticket.waiting && ticket.escalation_at && ticket.escalation_at > binds[:from] && ticket.escalation_at <= binds[:to] &&
            (binds[:unassigned] || ticket.owner_id != 1) &&
            WasalxTargetAlert.rows.none? { |row| [row.ticket_id, row.kind, row.escalation_at] == [ticket.id, binds[:kind], ticket.escalation_at] }
        end.sort_by(&:escalation_at).first(binds[:limit]).map(&:id)
      end

      def ended(binds)
        WasalxTargetAlert.rows.select do |row|
          row.active && Ticket.rows.none? { |ticket| ticket.id == row.ticket_id && ticket.waiting && ticket.escalation_at == row.escalation_at }
        end.first(binds[:limit]).map(&:id)
      end
    end
  end
end

class Relation
  include Enumerable
  def initialize(model, rows) = (@model, @rows = model, rows)
  def each(&) = @rows.each(&)
  def update_all(values) = @rows.each { |row| values.each { |key, value| row[key] = value } }
  def delete_all = @rows.each { |row| @model.rows.delete(row) }

  def where(query, *values)
    kept = @rows.select do |row|
      query == 'updated_at < ?' ? row.updated_at < values[0] : query.all? { |key, value| Array(value).include?(row[key]) }
    end
    Relation.new(@model, kept)
  end
end

class Record < OpenStruct
  class << self
    def rows = @rows ||= []
    def where(...) = Relation.new(self, rows.dup).where(...)
    def find_by(**query) = where(query).first
    def create!(**values) = new(id: rows.length + 1, updated_at: Time.now.utc, **values).tap { |row| rows << row }
  end
end

class Ticket < Record; end
class WasalxMembership < Record; end
class WasalxTargetAlertSetting < Record; end

class WasalxTargetAlert < Record
  def self.create!(**values)
    raise ActiveRecord::RecordNotUnique if find_by(**values.slice(:ticket_id, :kind, :escalation_at))

    super
  end
end

class User < Record
  def self.group_access(id, access) = rows.select { |user| access == 'read' && user.teams.include?(id) }
end

class TicketPolicy
  def initialize(user, ticket) = (@user, @ticket = user, ticket)
  def agent_read_access? = @user.teams.include?(@ticket.group_id)
end

require_relative '../zammad-package/lib/wasalx/target_alerts'

class PortalTargetAlertsContract < Minitest::Test
  NOW = Time.utc(2026, 12, 25, 10, 0, 0)
  SUPPORT = 1
  ESCALATIONS = 2

  def setup
    [Ticket, User, WasalxMembership, WasalxTargetAlert, WasalxTargetAlertSetting].each { |model| model.rows.clear }
    ActiveRecord::Base.queries = []
    Rails.logger.lines.clear
    @sent = []
    @failure = nil
    sent = @sent
    failure = -> { @failure }
    stub(Wasalx::Client, :post) do |path, payload, scope:|
      raise failure.call if failure.call

      sent << [path, scope, JSON.parse(JSON.generate(payload))]
      { 'accepted' => payload[:alerts].length }
    end
    stub(Wasalx::ServiceIdentity, :automation?) { |user| user.machine == true }
    stub(Wasalx::MembershipProjection, :native_access_matches?) { |user, _role, _state| user.active != false }
    person(11, teams: [SUPPORT])
    person(21, teams: [SUPPORT, ESCALATIONS], role: 'supervisor')
    person(22, teams: [ESCALATIONS])
    WasalxTargetAlertSetting.create!(name: 'default', warn_minutes: 10, missed_group_id: ESCALATIONS, missed_since: NOW - 3600)
  end

  def teardown
    @stubs.each { |target, name, original| target.define_singleton_method(name, original) }
  end

  def stub(target, name, &block)
    (@stubs ||= []) << [target, name, target.method(name)]
    target.define_singleton_method(name, &block)
  end

  def person(id, teams:, role: 'agent', state: 'ACTIVE', **values)
    User.rows << User.new(id: id, teams: teams, **values)
    WasalxMembership.create!(user_id: id, member_state: state, portal_role: role)
  end

  def ticket(id, minutes, owner: 11, waiting: true, group: SUPPORT)
    Ticket.rows << Ticket.new(id: id, number: 10_000 + id, group_id: group, owner_id: owner, waiting: waiting, title: 'Private title',
                              escalation_at: minutes && NOW + minutes * 60)
    Ticket.rows.last
  end

  def run_at(minutes = 0) = Wasalx::TargetAlerts.run(now: NOW + minutes * 60)
  def alerts = @sent.flat_map { |entry| entry[2]['alerts'] }
  def brief = alerts.map { |alert| alert.values_at('action', 'kind', 'ticket_id', 'users') }

  def test_the_owner_is_warned_once_and_the_team_hears_once_of_the_miss
    ticket(1, 5)
    ticket(2, 11)
    run_at
    assert_equal [['/internal/v1/zammad/target-alerts', 'zammad:target-alerts',
                   { 'alerts' => [{ 'action' => 'RAISE', 'kind' => 'DUE_SOON', 'ticket_id' => '1', 'due_at' => '2026-12-25T10:05:00.000Z',
                                    'ticket_number' => '10001', 'users' => ['11'] }] }]], @sent
    run_at
    assert_equal 1, @sent.length
    run_at(5)
    # 22 is in the team but cannot read this conversation.
    assert_equal [%w[RAISE MISSED 1] + [['21']], %w[RAISE DUE_SOON 2] + [['11']]], brief.drop(1)
    run_at(6)
    assert_equal 3, alerts.length
    refute_includes JSON.generate(alerts), 'Private title'
  end

  def test_an_answer_ends_the_alerts_and_a_later_target_warns_again
    row = ticket(1, 5)
    run_at
    row.waiting = false
    run_at(1)
    run_at(2)
    assert_equal({ 'action' => 'RESOLVE', 'kind' => 'DUE_SOON', 'ticket_id' => '1', 'due_at' => '2026-12-25T10:05:00.000Z' }, alerts[1])
    assert_equal 2, alerts.length
    row.waiting = true
    row.escalation_at = NOW + 30 * 60
    run_at(25)
    assert_equal ['RAISE', '2026-12-25T10:30:00.000Z'], alerts[2].values_at('action', 'due_at')
    Ticket.rows.clear
    run_at(26)
    assert_equal ['RESOLVE', '2026-12-25T10:30:00.000Z'], alerts[3].values_at('action', 'due_at')
  end

  def test_answered_unassigned_and_old_misses_stay_quiet
    ticket(1, 5, waiting: false)
    ticket(2, 5, owner: 1)
    ticket(3, -61)
    ticket(4, nil)
    run_at
    assert_empty @sent
    WasalxTargetAlertSetting.rows.first.warn_minutes = nil
    WasalxTargetAlertSetting.rows.first.missed_group_id = nil
    ticket(5, 5)
    ticket(6, -5)
    run_at
    WasalxTargetAlertSetting.rows.clear
    run_at
    assert_empty @sent
  end

  def test_only_current_staff_who_can_read_the_conversation_are_told
    person(31, teams: [SUPPORT, ESCALATIONS], role: 'auditor')
    person(32, teams: [SUPPORT, ESCALATIONS], state: 'SUSPENDED')
    person(33, teams: [SUPPORT, ESCALATIONS], active: false)
    person(34, teams: [SUPPORT, ESCALATIONS], machine: true)
    User.rows << User.new(id: 35, teams: [SUPPORT, ESCALATIONS])
    ticket(1, -1)
    ticket(2, 5, owner: 22)
    ticket(3, 5, owner: 32)
    run_at
    assert_equal [%w[RAISE MISSED 1] + [['21']]], brief
    # Nobody to tell is settled as well, so it is not looked at every minute.
    assert_equal [true, false, false], WasalxTargetAlert.rows.sort_by(&:ticket_id).map(&:active)
    run_at
    assert_equal 1, alerts.length
  end

  def test_a_lost_request_is_sent_again_and_nothing_is_recorded_before
    ticket(1, 5)
    @failure = Wasalx::Client::TemporaryRequestFailed.new('synthetic', http_status: 503)
    run_at
    assert_empty WasalxTargetAlert.rows
    assert_equal ['event=wasalx_target_alerts_deferred error=Wasalx::Client::TemporaryRequestFailed status=503'], Rails.logger.lines
    @failure = nil
    run_at(1)
    assert_equal 1, alerts.length
    # A warning that could not be sent in time is dropped; only the miss is reported.
    ticket(2, 3)
    @failure = Wasalx::Client::PermanentRequestFailed.new('synthetic', http_status: 404)
    run_at(2)
    @failure = nil
    run_at(4)
    assert_equal [%w[RAISE MISSED 2] + [['21']]], brief.drop(1)
  end

  def test_an_answer_that_arrives_during_the_run_stops_the_alert
    row = ticket(1, 5)
    original = Ticket.method(:where)
    Ticket.define_singleton_method(:where) do |query|
      row.escalation_at = NOW + 86_400
      original.call(query)
    end
    run_at
    assert_empty @sent
  ensure
    Ticket.singleton_class.send(:remove_method, :where)
  end

  def test_requests_are_split_and_settled_rows_are_removed_after_90_days
    45.times { |index| ticket(index + 1, 5) }
    run_at
    assert_equal [20, 20, 5], @sent.map { |entry| entry[2]['alerts'].length }
    WasalxTargetAlert.rows.each { |row| row.updated_at = NOW - 91 * 86_400 }
    WasalxTargetAlert.rows.first(3).each { |row| row.active = false }
    run_at
    assert_equal 42, WasalxTargetAlert.rows.length
  end

  def test_the_queries_use_native_escalation_and_the_shared_waiting_rule
    [Wasalx::TargetAlerts::DUE, Wasalx::TargetAlerts::ENDED].each do |sql|
      assert_includes sql, Wasalx::PortalReports::WAITING.strip
      assert_includes sql, 'tickets.escalation_at'
    end
    run_at
    missed, soon = ActiveRecord::Base.queries.last(2).map(&:last)
    assert_equal({ limit: 100, kind: 'MISSED', from: NOW - 3600, to: NOW, unassigned: true }, missed)
    assert_equal({ limit: 100, kind: 'DUE_SOON', from: NOW, to: NOW + 600, unassigned: false }, soon)
  end
end
