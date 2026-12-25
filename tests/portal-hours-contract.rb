# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require 'minitest/autorun'
require 'ostruct'
require 'json'
require 'time'

module ActiveRecord
  class RecordNotFound < StandardError; end
end

module Exceptions
  class Forbidden < StandardError; end
end

class Object
  def blank?; respond_to?(:empty?) ? empty? : !self; end
  def present?; !blank?; end
end

class Hash
  def with_indifferent_access; JSON.parse(JSON.generate(self)); end
end

module ActiveSupport
  module Concern
    def included(base = nil, &block)
      block ? @block = block : base.class_eval(&@block)
    end
  end
end

module UserInfo
  class << self; attr_accessor :current_user_id; end
end

module Wasalx
  module PortalDelegation
    UUID = /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i
  end
end
require_relative '../zammad-package/lib/wasalx/service_identity'

# A small in-memory table with the relation calls the operations use.
class Relation
  include Enumerable
  def initialize(model, rows); @model, @rows = model, rows; end
  def each(&block) = @rows.each(&block)
  def reorder(**) = Relation.new(@model, @rows.sort_by(&:id))
  def limit(count) = Relation.new(@model, @rows.first(count))
  def pluck(*names) = @rows.map { |row| names.length == 1 ? row[names[0]] : names.map { |name| row[name] } }

  def where(query, *values)
    kept = case query
           when 'id > ?' then @rows.select { |row| row.id > values[0] }
           when 'created_at < ?' then @rows.select { |row| row.created_at < values[0] }
           else @rows.select { |row| query.all? { |key, value| Array(value).map(&:to_s).include?(row[key].to_s) } }
           end
    Relation.new(@model, kept)
  end

  def delete_all = @rows.each { |row| @model.rows.delete(row) }
end

class Table < OpenStruct
  class << self
    def rows = @rows ||= []
    def reset! = @rows = []
    def all = Relation.new(self, rows)
    def where(...) = all.where(...)
    def reorder(...) = all.reorder(...)
    def find_each(&block) = rows.dup.each(&block)
    def lock = self
    def find(id) = find_by(id: id.to_i) || raise(ActiveRecord::RecordNotFound)
    def find_by(**query) = where(query).first
    def find_or_initialize_by(**query) = find_by(**query) || new(**query)
    def create!(**values) = new(**values).tap(&:save!)
    def group(column) = OpenStruct.new(count: rows.group_by { |row| row[column] }.transform_values(&:length))
    def connection = @connection ||= Object.new.tap { |value| value.define_singleton_method(:execute) { |_sql| nil } }
  end
  def new_record? = id.nil?
  def assign_attributes(values) = values.each { |key, value| self[key] = value }

  def save!
    raise 'write outside a transaction' unless Transaction.open

    self.created_at ||= Time.now.utc
    self.id ||= (self.class.rows.map(&:id).max || 0) + 1
    self.class.rows << self unless self.class.rows.any? { |row| row.equal?(self) }
  end

  def update!(values)
    assign_attributes(values)
    save!
  end

  def destroy! = self.class.rows.delete_if { |row| row.equal?(self) }
end

class Calendar < Table
  def self.timezones = { 'UTC' => 0, 'Asia/Riyadh' => 3 }
end
class Sla < Table; end
class Trigger < Table; end
class Job < Table; end
class Group < Table; end
class WasalxTargetAlertSetting < Table
  def initialize(**values) = super(version: 0, **values)
end
class WasalxAdminOperation < Table
  def self.create!(**values) = super(**values, result: JSON.parse(JSON.generate(values.fetch(:result))))
end

module Transaction
  class << self
    attr_accessor :open
    def execute
      self.open = true
      yield
    ensure
      self.open = false
    end
  end
end

ActiveRecord::Base = Class.new(Table) { singleton_class.attr_accessor :table_name }
require_relative '../zammad-package/app/models/wasalx_availability'
require_relative '../zammad-package/lib/wasalx/portal_hours'
require_relative '../zammad-package/lib/wasalx/portal_targets'
require_relative '../zammad-package/lib/wasalx/portal_target_alerts'
require_relative '../zammad-package/lib/wasalx/portal_availability'
class Ticket; end
require_relative '../zammad-package/app/models/ticket/respects_wasalx_availability'

class PortalHoursContract < Minitest::Test
  Conflict = Wasalx::PortalSetupOperation::Conflict
  OWNER = '30000000-0000-4000-8000-000000000001'
  OPEN = { 'active' => true, 'ranges' => [['09:00', '12:00'], ['13:00', '17:00']] }.freeze
  CLOSED = { 'active' => false, 'ranges' => [] }.freeze
  DAYS = %w[mon tue wed thu fri sat sun].to_h { |day| [day, day == 'fri' ? CLOSED : OPEN] }.freeze

  def setup
    ENV['WASALX_SERVICE_JWT_SECRET'] = 'synthetic-hours-secret'
    [Calendar, Sla, Trigger, Job, Group, WasalxAdminOperation, WasalxAvailability, WasalxTargetAlertSetting].each(&:reset!)
    UserInfo.current_user_id = 9
    @sequence = 0
    @permissions = %w[admin.calendar admin.sla]
    @actor = person(9)
    Transaction.execute do
      Calendar.create!(name: 'Main', timezone: 'UTC', default: true, business_hours: hours('mon' => ['09:00', '17:00']), public_holidays: {})
      Group.create!(name: 'Support')
      Group.create!(name: 'Sales')
    end
  end

  def person(id)
    permissions = @permissions
    Object.new.tap do |actor|
      actor.define_singleton_method(:id) { id }
      actor.define_singleton_method(:reload) { self }
      actor.define_singleton_method(:permissions?) { |name| permissions.include?(name) }
      actor.define_singleton_method(:permissions!) { |name| permissions.include?(name) || raise(Exceptions::Forbidden) }
    end
  end

  def hours(days) = days.transform_values { |range| { 'active' => true, 'timeframes' => [range] } }
  def operation = format('10000000-0000-4000-8000-%012d', @sequence += 1)

  def call(kind, input = {}, actor: @actor, authorizer: -> { actor })
    type = { 'HOURS' => Wasalx::PortalHours, 'TARGET' => Wasalx::PortalTargets, 'AVAILABILITY' => Wasalx::PortalAvailability,
             'SETUP' => Wasalx::PortalSetupReceipts }.fetch(kind.split('_')[0])
    type = Wasalx::PortalTargetAlerts if kind.start_with?('TARGET_ALERTS_')
    envelope = { 'operation' => kind, 'input' => input, 'actor' => { 'user_id' => OWNER } }
    JSON.parse(JSON.generate(type.new(actor: actor, envelope: envelope, authorizer: authorizer).call))
  end

  def hours_input(**changes)
    { 'operation_id' => operation, 'name' => 'Riyadh', 'timezone' => 'Asia/Riyadh', 'days' => DAYS, 'holidays' => [] }.merge(changes.transform_keys(&:to_s))
  end

  def target_input(**changes)
    { 'operation_id' => operation, 'name' => 'Fast', 'hours_id' => '1', 'team_ids' => ['1'], 'first_reply_minutes' => 30,
      'update_minutes' => nil, 'close_minutes' => 480 }.merge(changes.transform_keys(&:to_s))
  end

  def listed(kind, id) = call("#{kind}_LIST")['items'].find { |item| item['id'] == id.to_s }

  def test_hours_round_trip_native_shape_and_replay_one_effect
    input = hours_input(holidays: [{ 'date' => '2026-09-23', 'name' => 'National day' }])
    first = call('HOURS_CREATE', input)
    assert_equal({ 'state' => 'APPLIED', 'hours_id' => '2' }, first)
    assert_equal first, call('HOURS_CREATE', input)
    assert_equal 2, Calendar.rows.length
    native = Calendar.find(2)
    assert_equal({ 'active' => true, 'timeframes' => [['09:00', '12:00'], ['13:00', '17:00']] }, native.business_hours['mon'])
    assert_equal({ '2026-09-23' => { 'active' => true, 'summary' => 'National day' } }, native.public_holidays)
    item = listed('HOURS', 2)
    assert_equal DAYS, item['days']
    assert_equal input['holidays'], item['holidays']
    assert_equal [false, true, 0], item.values_at('default', 'editable', 'used_by')
    assert_raises(Conflict) { call('HOURS_CREATE', input.merge('name' => 'Changed')) }
    assert_equal %w[Asia/Riyadh UTC], call('HOURS_LIST')['timezones']
  end

  def test_setup_receipt_reports_and_fences_hours_and_target_writes
    receipts = Wasalx::PortalSetupReceipts
    (Wasalx::PortalHours::HOURS_WRITES + Wasalx::PortalTargets::TARGET_WRITES).each { |kind| assert receipts.privileged?(kind, {}), kind }
    refute receipts.privileged?('AVAILABILITY_SAVE', {})
    input = hours_input
    first = call('HOURS_CREATE', input)
    assert_equal first, call('SETUP_RECEIPT', { 'operation_id' => input['operation_id'], 'kind' => 'HOURS_CREATE' })
    late = target_input
    cancel = { 'operation_id' => late['operation_id'], 'kind' => 'TARGET_CREATE', 'cancel_if_missing' => true }
    assert_equal({ 'state' => 'CANCELLED' }, call('SETUP_RECEIPT', cancel))
    assert_raises(Conflict) { call('TARGET_CREATE', late) }
    assert_empty Sla.rows
    @permissions.replace(%w[admin.calendar])
    assert_raises(Exceptions::Forbidden) { call('SETUP_RECEIPT', cancel) }
  end

  def test_hours_reject_bad_zones_ranges_days_holidays_and_unknown_fields
    range = ->(*ranges) { DAYS.merge('mon' => { 'active' => true, 'ranges' => ranges }) }
    invalid = [
      { timezone: 'Mars/Base' }, { name: ' ' }, { name: "a\nb" }, { days: DAYS.except('sun') },
      { days: DAYS.transform_values { CLOSED } }, { days: range.call }, { days: range.call(['17:00', '09:00']) },
      { days: range.call(['09:00', '13:00'], ['12:59', '17:00']) }, { days: range.call(['9:00', '17:00']) }, { days: range.call(['09:00', '25:00']) },
      { days: range.call(['09:00', '10:00', '11:00']) }, { holidays: [{ 'date' => '2026-02-30', 'name' => 'x' }] },
      { holidays: [{ 'date' => '2026-02-03', 'name' => 'x' }] * 2 }, { default: 'yes' }, { extra: 1 }
    ]
    invalid.each { |change| assert_raises(ArgumentError, change.inspect) { call('HOURS_CREATE', hours_input(**change)) } }
    assert_raises(ArgumentError) { call('HOURS_LIST', { 'before' => '1' }) }
    assert_equal 1, Calendar.rows.length
    assert_empty WasalxAdminOperation.rows
    touching = range.call(['12:00', '24:00'], ['00:00', '12:00'])
    call('HOURS_CREATE', hours_input(days: touching))
    assert_equal [['00:00', '12:00'], ['12:00', '23:59']], Calendar.find(2).business_hours['mon']['timeframes']
  end

  def test_hours_save_is_versioned_and_keeps_feed_holidays_switched_off
    calendar = Calendar.find(1)
    calendar.public_holidays = { '2026-01-01' => { 'active' => true, 'summary' => "New\nYear", 'feed' => 'abc' },
                                 '2026-02-01' => { 'active' => true, 'summary' => 'Feed day', 'feed' => 'abc' },
                                 '2026-03-01' => { 'active' => true, 'summary' => 'Own day' } }
    item = listed('HOURS', 1)
    assert_equal ['New Year', 'Feed day', 'Own day'], item['holidays'].map { |row| row['name'] }
    input = hours_input(hours_id: '1', expected_version: item['version'], holidays: item['holidays'].first(1))
    call('HOURS_SAVE', input)
    assert_equal({ '2026-01-01' => { 'active' => true, 'summary' => "New\nYear", 'feed' => 'abc' },
                   '2026-02-01' => { 'active' => false, 'summary' => 'Feed day', 'feed' => 'abc' } }, calendar.public_holidays)
    assert calendar.default
    assert_raises(Conflict) { call('HOURS_SAVE', input.merge('operation_id' => operation)) }
    current = listed('HOURS', 1)['version']
    assert_raises(ArgumentError) { call('HOURS_SAVE', input.merge('operation_id' => operation, 'expected_version' => current, 'default' => false)) }
  end

  def test_default_or_used_hours_cannot_be_deleted
    remove = ->(id) { call('HOURS_DELETE', { 'operation_id' => operation, 'hours_id' => id, 'expected_version' => listed('HOURS', id)['version'] }) }
    assert_raises(Conflict) { remove.call('1') }
    call('HOURS_CREATE', hours_input)
    call('TARGET_CREATE', target_input(hours_id: '2'))
    assert_equal 1, listed('HOURS', 2)['used_by']
    assert_raises(Conflict) { remove.call('2') }
    Sla.reset!
    Transaction.execute do
      Trigger.create!(condition: { 'execution_time.calendar_id' => { 'operator' => 'is in working time', 'value' => '2' } })
      Job.create!(condition: { 'operator' => 'AND', 'conditions' => [{ 'operator' => 'NOT', 'conditions' => [{ 'name' => 'execution_time.calendar_id', 'value' => 2 }] }] })
    end
    assert_equal 2, listed('HOURS', 2)['used_by']
    assert_raises(Conflict) { remove.call('2') }
    [Trigger, Job].each(&:reset!)
    assert_equal 'APPLIED', remove.call('2')['state']
    assert_equal [1], Calendar.rows.map(&:id)
  end

  def test_targets_round_trip_the_native_team_condition
    input = target_input(team_ids: %w[2 1])
    result = call('TARGET_CREATE', input)
    assert_equal result, call('TARGET_CREATE', input)
    native = Sla.find(1)
    assert_equal({ 'ticket.group_id' => { 'operator' => 'is', 'value' => %w[1 2] } }, native.condition)
    assert_equal [30, nil, nil, 480, 'create'], [native.first_response_time, native.response_time, native.update_time, native.solution_time, native.screen]
    item = listed('TARGET', 1)
    assert_equal ['Main', '1', %w[1 2], 30, nil, 480, true], item.values_at('hours_name', 'hours_id', 'team_ids', 'first_reply_minutes', 'update_minutes', 'close_minutes', 'editable')
    changed = target_input(target_id: '1', expected_version: item['version'], team_ids: [], update_minutes: 60)
    call('TARGET_SAVE', changed)
    assert_equal [{}, 60, 'edit'], [native.condition, native.update_time, native.screen]
    assert_equal [[], true], listed('TARGET', 1).values_at('team_ids', 'editable')
    assert_raises(Conflict) { call('TARGET_SAVE', changed.merge('operation_id' => operation)) }
    call('TARGET_DELETE', { 'operation_id' => operation, 'target_id' => '1', 'expected_version' => listed('TARGET', 1)['version'] })
    assert_empty Sla.rows
  end

  def alerts_input(**changes)
    { 'operation_id' => operation, 'expected_version' => '0', 'warn_minutes' => 10, 'missed_team_id' => '2' }.merge(changes.transform_keys(&:to_s))
  end

  def test_target_alerts_are_off_until_saved_and_every_save_is_versioned_and_receipted
    off = { 'warn_minutes' => nil, 'missed_team_id' => nil, 'missed_team_name' => nil, 'version' => '0', 'can_manage' => true }
    assert_equal off, call('TARGET_ALERTS_SHOW')
    input = alerts_input
    saved = call('TARGET_ALERTS_SAVE', input)
    assert_equal({ 'state' => 'APPLIED', 'version' => '1' }, saved)
    assert_equal saved, call('TARGET_ALERTS_SAVE', input)
    assert_equal saved, call('SETUP_RECEIPT', { 'operation_id' => input['operation_id'], 'kind' => 'TARGET_ALERTS_SAVE' })
    assert_equal off.merge('warn_minutes' => 10, 'missed_team_id' => '2', 'missed_team_name' => 'Sales', 'version' => '1'), call('TARGET_ALERTS_SHOW')
    assert_raises(Conflict) { call('TARGET_ALERTS_SAVE', input.merge('warn_minutes' => 5)) }
    assert_raises(Conflict) { call('TARGET_ALERTS_SAVE', alerts_input) }
    # Another team keeps the moment from which misses count; turning it on again starts a new one.
    row = WasalxTargetAlertSetting.rows.first
    row.missed_since = Time.utc(2026, 1, 1)
    call('TARGET_ALERTS_SAVE', alerts_input(expected_version: '1', missed_team_id: '1'))
    assert_equal Time.utc(2026, 1, 1), row.missed_since
    call('TARGET_ALERTS_SAVE', alerts_input(expected_version: '2', warn_minutes: nil, missed_team_id: nil))
    assert_equal [nil, nil, nil], [row.warn_minutes, row.missed_group_id, row.missed_since]
    call('TARGET_ALERTS_SAVE', alerts_input(expected_version: '3'))
    assert_operator row.missed_since, :>, Time.now - 60
  end

  def test_target_alerts_refuse_bad_values_and_people_who_may_not_change_targets
    [{ warn_minutes: 0 }, { warn_minutes: 1441 }, { warn_minutes: '10' }, { missed_team_id: '99' }, { missed_team_id: 2 }, { extra: 1 }].each do |change|
      assert_raises(ArgumentError, change.inspect) { call('TARGET_ALERTS_SAVE', alerts_input(**change)) }
    end
    assert_raises(ArgumentError) { call('TARGET_ALERTS_SAVE', alerts_input.except('missed_team_id')) }
    assert Wasalx::PortalSetupReceipts.privileged?('TARGET_ALERTS_SAVE', {})
    @permissions.replace(%w[admin.calendar])
    assert_equal false, call('TARGET_ALERTS_SHOW')['can_manage']
    assert_raises(Exceptions::Forbidden) { call('TARGET_ALERTS_SAVE', alerts_input) }
    assert_empty WasalxTargetAlertSetting.rows
  end

  def test_targets_reject_missing_teams_hours_and_times
    [{ team_ids: ['99'] }, { team_ids: %w[1 1] }, { team_ids: '1' }, { first_reply_minutes: nil, close_minutes: nil },
     { first_reply_minutes: 0 }, { close_minutes: 1.5 }, { name: '' }, { active: true }].each do |change|
      assert_raises(ArgumentError, change.inspect) { call('TARGET_CREATE', target_input(**change)) }
    end
    assert_raises(ActiveRecord::RecordNotFound) { call('TARGET_CREATE', target_input(hours_id: '77')) }
    assert_raises(ArgumentError) { call('TARGET_CREATE', target_input.except('update_minutes')) }
    assert_empty Sla.rows
  end

  def test_native_rules_this_screen_cannot_show_are_never_overwritten
    simple = { 'ticket.group_id' => { 'operator' => 'is', 'value' => '1' } }
    unknown = [
      [simple.merge('ticket.priority_id' => { 'operator' => 'is', 'value' => '3' }), nil],
      [{ 'ticket.group_id' => { 'operator' => 'is not', 'value' => ['1'] } }, nil],
      [{ 'operator' => 'OR', 'conditions' => [{ 'name' => 'ticket.group_id', 'operator' => 'is', 'value' => ['1'] }] }, nil],
      [{ 'ticket.group_id' => { 'operator' => 'is', 'value' => ['404'] } }, nil],
      [simple, 45]
    ]
    Transaction.execute do
      Sla.create!(name: 'Native simple', calendar_id: 1, condition: simple, first_response_time: 10)
      unknown.each { |condition, response| Sla.create!(name: 'Native', calendar_id: 1, condition: condition, first_response_time: 10, response_time: response) }
    end
    items = call('TARGET_LIST')['items']
    assert_equal [true, false, false, false, false, false], items.map { |item| item['editable'] }
    assert_equal ['1'], items[0]['team_ids']
    before = Sla.rows.map { |row| row.to_h.dup }
    items.drop(1).each do |item|
      base = { 'operation_id' => operation, 'target_id' => item['id'], 'expected_version' => item['version'] }
      assert_raises(Conflict) { call('TARGET_SAVE', target_input.merge(base)) }
      assert_raises(Conflict) { call('TARGET_DELETE', base.merge('operation_id' => operation)) }
    end
    assert_equal before, Sla.rows.map(&:to_h)
    page = call('TARGET_LIST', { 'limit' => 4 })
    assert_equal ['4', 4], [page['next_cursor'], page['items'].length]
    assert_equal %w[5 6], call('TARGET_LIST', { 'limit' => 4, 'cursor' => '4' })['items'].map { |item| item['id'] }
  end

  def test_setup_writes_need_native_permission_and_a_current_actor
    @permissions.clear
    assert_equal false, call('HOURS_LIST')['can_manage']
    assert_equal false, call('TARGET_LIST')['can_manage']
    assert_raises(Exceptions::Forbidden) { call('HOURS_CREATE', hours_input) }
    assert_raises(Exceptions::Forbidden) { call('TARGET_CREATE', target_input) }
    @permissions.push('admin.calendar', 'admin.sla')
    assert_raises(Exceptions::Forbidden) { call('HOURS_CREATE', hours_input, authorizer: -> { person(10) }) }
    input = hours_input
    call('HOURS_CREATE', input)
    assert_raises(Conflict) { call('HOURS_CREATE', input, actor: person(10)) }
    assert_equal 2, Calendar.rows.length
  end

  def test_availability_is_personal_idempotent_and_marks_owners
    @permissions.clear
    assert_equal({ 'available' => true, 'since' => nil }, call('AVAILABILITY_SHOW'))
    input = { 'operation_id' => operation, 'available' => false }
    away = call('AVAILABILITY_SAVE', input)
    assert_equal away, call('AVAILABILITY_SAVE', input)
    assert_equal({ 'available' => false, 'since' => away['since'] }, call('AVAILABILITY_SHOW'))
    assert_equal true, call('AVAILABILITY_SHOW', actor: person(10))['available']
    assert_raises(Conflict) { call('AVAILABILITY_SAVE', input.merge('available' => true)) }
    assert_raises(ArgumentError) { call('AVAILABILITY_SAVE', { 'operation_id' => operation, 'available' => true, 'user_id' => '10' }) }
    again = call('AVAILABILITY_SAVE', { 'operation_id' => operation, 'available' => false })
    assert_equal away['since'], again['since']
    users = [9, 10].map { |id| OpenStruct.new(id: id, fullname: "Agent #{id}") }
    assert_equal [{ id: '9', name: 'Agent 9', available: false }, { id: '10', name: 'Agent 10', available: true }], Wasalx::PortalAvailability.owners(users)
    WasalxAdminOperation.rows.each { |row| row.created_at = Time.now.utc - 31 * 86_400 }
    call('AVAILABILITY_SAVE', { 'operation_id' => operation, 'available' => true })
    assert_equal 1, WasalxAdminOperation.rows.length
  end

  class FakeTicket
    class << self
      attr_reader :hooks
      def before_create(name, **options) = (@hooks ||= []) << [:create, name, options]
      def before_update(name, **options) = (@hooks ||= []) << [:update, name, options]
    end
    include Ticket::RespectsWasalxAvailability
    attr_accessor :owner_id, :owner_id_in_database
    def initialize(owner, before = nil) = (@owner_id, @owner_id_in_database = owner, before)
    def new_record? = owner_id_in_database.nil?
    def will_save_change_to_owner_id? = owner_id != owner_id_in_database
    def save = send(:keep_away_owner_unassigned)
  end

  def test_automation_never_assigns_someone_away_but_people_still_can
    call('AVAILABILITY_SAVE', { 'operation_id' => operation, 'available' => false })
    assert_equal [true, true], FakeTicket.hooks.map { |hook| hook[2][:prepend] }
    owner = lambda do |actor, *owners|
      UserInfo.current_user_id = actor
      FakeTicket.new(*owners).tap(&:save).owner_id
    end
    assert_equal 1, owner.call(nil, 9)
    assert_equal 1, owner.call(1, 9, 1)
    assert_equal 7, owner.call(1, 9, 7)
    assert_equal 10, owner.call(1, 10, 1)
    assert_equal 9, owner.call(1, 9, 9)
    machine = Class.new { def self.find_by(id:) = OpenStruct.new(id: id) }
    Object.const_set(:User, machine)
    identity = Wasalx::ServiceIdentity
    original = identity.method(:automation?)
    identity.define_singleton_method(:automation?) { |user| user.id == 50 }
    assert_equal 1, owner.call(50, 9)
    assert_equal 9, owner.call(50, 9, 1)
    assert_equal 9, owner.call(12, 9)
    assert_equal 9, owner.call(12, 9, 1)
  ensure
    identity.define_singleton_method(:automation?, original) if original
    Object.send(:remove_const, :User) if machine
  end
end
