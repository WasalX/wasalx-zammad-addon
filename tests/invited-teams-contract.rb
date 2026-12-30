# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require 'json'
require 'minitest/autorun'
require 'ostruct'

module ActiveSupport
  module Concern
    def included(_base = nil, &) = nil
  end
end

class Relation
  include Enumerable
  def initialize(rows) = @rows = rows
  def each(&) = @rows.each(&)
  def order(*keys) = Relation.new(@rows.sort_by { |row| keys.map { |key| row[key] } })
  def pluck(*keys) = @rows.map { |row| keys.map { |key| row[key] } }
  def find_by(**query) = where(**query).first

  def where(**query)
    Relation.new(@rows.select { |row| query.all? { |key, value| Array(value).include?(row[key]) } })
  end
end

class Record < OpenStruct
  class << self
    def rows = @rows ||= []
    def lock = Relation.new(rows)
    def where(**query) = lock.where(**query)
    def find_by(**query) = lock.find_by(**query)
    def create!(**values) = new(**values).tap { |row| rows << row }
    def connection = self
    def execute(sql) = LOCKS << sql
  end
end

LOCKS = []
class Group < Record; end
class UserGroup < Record; end
class WasalxMembership < Record; end
class WasalxAdminOperation < Record; end

# Like the native setter: the map replaces every direct grant of the person.
class User < Record
  def group_ids_access_map=(map)
    UserGroup.rows.reject! { |row| row.user_id == id }
    map.each { |group, access| access.each { |name| UserGroup.create!(user_id: id, group_id: group.to_i, access: name) } }
  end

  def save! = self.saves = saves.to_i + 1
end

module Transaction
  def self.execute = yield
end

%w[service_identity membership_projection portal_team_administration invited_teams].each do |library|
  require_relative "../zammad-package/lib/wasalx/#{library}"
end

module Wasalx
  module ServiceIdentity
    def self.automation?(user) = user.machine == true
  end

  class MembershipProjection
    def self.native_access_matches?(user, _role, _state) = user.active != false
  end
end

class InvitedTeamsContract < Minitest::Test
  TENANT = '10000000-0000-4000-8000-000000000001'
  INSTANCE = '11000000-0000-4000-8000-000000000001'
  MEMBER = '30000000-0000-4000-8000-000000000003'
  INVITATION = '40000000-0000-4000-8000-000000000004'
  REPLY = %w[read create change overview].freeze
  SERVICE = OpenStruct.new(id: 2)

  def setup
    [Group, UserGroup, WasalxMembership, WasalxAdminOperation, User].each { |model| model.rows.clear }
    LOCKS.clear
    ENV['WASALX_TENANT_ID'] = TENANT
    ENV['WASALX_ZAMMAD_INSTANCE_ID'] = INSTANCE
    Group.create!(id: 1, active: true)
    Group.create!(id: 2, active: true)
    Group.create!(id: 3, active: false)
    @user = User.create!(id: 12, active: true)
    @row = WasalxMembership.create!(portal_user_id: MEMBER, tenant_id: TENANT, instance_id: INSTANCE, user_id: 12,
                                    member_state: 'ACTIVE', portal_role: 'agent', revision: 1)
  end

  def payload(teams: [{ 'team_id' => '1', 'access' => REPLY }], **changes)
    { 'action' => 'GRANT_TEAMS', 'tenant_id' => TENANT, 'instance_id' => INSTANCE, 'user_id' => MEMBER, 'native_user_id' => '12',
      'revision' => 1, 'invitation_id' => INVITATION, 'teams' => teams }.merge(changes.transform_keys(&:to_s))
  end

  def grant(**changes) = JSON.parse(JSON.generate(Wasalx::InvitedTeams.call(payload(**changes), service_user: SERVICE)))

  def access(team) = UserGroup.where(user_id: 12, group_id: team).map(&:access).sort

  def test_the_chosen_access_is_given_and_other_teams_stay
    UserGroup.create!(user_id: 12, group_id: 2, access: 'overview')
    assert_equal({ 'state' => 'APPLIED', 'requested_team_ids' => ['1'], 'applied_team_ids' => ['1'],
                   'missing_team_ids' => [], 'team_ids' => ['1'] }, grant)
    assert_equal REPLY.sort, access(1)
    assert_equal ['overview'], access(2)
    assert_equal [1, 2], [@user.saves, @user.updated_by_id]
    assert_match(/pg_advisory_xact_lock/, LOCKS.first)
  end

  def test_a_second_run_answers_from_the_receipt_and_keeps_a_manual_change
    first = grant
    UserGroup.rows.clear
    UserGroup.create!(user_id: 12, group_id: 1, access: 'read')
    @row.revision = 2
    assert_equal first, grant(revision: 2)
    assert_equal ['read'], access(1)
    assert_equal [1, 1], [WasalxAdminOperation.rows.length, @user.saves]
    # One receipt belongs to one invitation of one person with one choice.
    assert_equal 'CONFLICT', grant(teams: [{ 'team_id' => '2', 'access' => ['full'] }])['state']
    assert_equal 'CONFLICT', grant(user_id: MEMBER.sub('3', '5'))['state']
    assert_empty access(2)
  end

  def test_a_legacy_reduced_receipt_is_reported_as_partial_on_replay
    requested = payload(teams: [{ 'team_id' => '1', 'access' => REPLY }, { 'team_id' => '2', 'access' => REPLY }])
    WasalxAdminOperation.create!(operation_id: INVITATION, portal_user_id: MEMBER, native_user_id: 12,
                                 kind: Wasalx::InvitedTeams::KIND, target_id: nil,
                                 request_sha256: Wasalx::ServiceIdentity.digest(requested.slice('user_id', 'invitation_id', 'teams')),
                                 result: { 'state' => 'APPLIED', 'team_ids' => ['1'] })
    assert_equal({ 'state' => 'PARTIAL', 'requested_team_ids' => ['1', '2'],
                   'applied_team_ids' => ['1'], 'missing_team_ids' => ['2'], 'team_ids' => ['1'] },
                  grant(teams: requested['teams']))
  end

  def test_a_missing_or_turned_off_team_is_left_out_and_the_rest_is_given
    teams = %w[3 9 2].map { |id| { 'team_id' => id, 'access' => %w[read overview] } }
    assert_equal({ 'state' => 'PARTIAL', 'requested_team_ids' => %w[2 3 9],
                   'applied_team_ids' => ['2'], 'missing_team_ids' => %w[3 9], 'team_ids' => ['2'] }, grant(teams: teams))
    assert_equal %w[overview read], access(2)
    assert_empty access(3)
  end

  def test_when_no_team_is_left_the_invitation_is_still_settled
    assert_equal({ 'state' => 'PARTIAL', 'requested_team_ids' => ['9'], 'applied_team_ids' => [],
                   'missing_team_ids' => ['9'], 'team_ids' => [] }, grant(teams: [{ 'team_id' => '9', 'access' => ['full'] }]))
    assert_nil @user.saves
    assert_equal 1, WasalxAdminOperation.rows.length
  end

  def test_access_the_account_already_has_is_never_lowered
    UserGroup.create!(user_id: 12, group_id: 1, access: 'full')
    UserGroup.create!(user_id: 12, group_id: 2, access: 'read')
    grant(teams: [{ 'team_id' => '1', 'access' => ['read'] }, { 'team_id' => '2', 'access' => %w[read change] }])
    assert_equal ['full'], access(1)
    assert_equal %w[change read], access(2)
  end

  def test_nothing_is_given_or_settled_until_the_exact_active_account_exists
    [{ user_id: nil }, { member_state: 'SUSPENDED' }, { portal_role: 'auditor' }, { portal_role: 'tenant_admin' }, { revision: 2 },
     { tenant_id: INSTANCE }, { instance_id: TENANT }].each do |change|
      before = @row.to_h
      change.each { |key, value| @row[key] = value }
      assert_equal 'UNAVAILABLE', grant['state'], change.inspect
      before.each { |key, value| @row[key] = value }
    end
    assert_equal 'UNAVAILABLE', grant(native_user_id: '13')['state']
    @user.machine = true
    assert_equal 'UNAVAILABLE', grant['state']
    @user.machine = false
    @user.active = false
    assert_equal 'UNAVAILABLE', grant['state']
    assert_empty UserGroup.rows
    assert_empty WasalxAdminOperation.rows
    @user.active = true
    assert_equal 'APPLIED', grant['state']
  end

  def test_other_workspaces_and_malformed_requests_are_refused
    [{ tenant_id: INSTANCE }, { instance_id: TENANT }, { invitation_id: 'x' }, { revision: 0 }, { native_user_id: '0' }, { extra: true },
     { teams: [] }, { teams: {} }, { teams: [{ 'team_id' => 1, 'access' => REPLY }] }, { teams: [{ 'team_id' => '1', 'access' => [] }] },
     { teams: [{ 'team_id' => '1', 'access' => %w[full read] }] }, { teams: [{ 'team_id' => '1', 'access' => ['admin'] }] },
     { teams: [{ 'team_id' => '1', 'access' => ['read'] }] * 2 },
     { teams: (1..21).map { |id| { 'team_id' => id.to_s, 'access' => ['read'] } } }].each do |change|
      assert_raises(ArgumentError, change.inspect) { grant(**change) }
    end
    assert_empty WasalxAdminOperation.rows
  end
end
