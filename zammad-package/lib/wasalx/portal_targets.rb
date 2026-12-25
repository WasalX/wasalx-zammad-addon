# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require_relative 'portal_setup_operation'
require_relative 'portal_setup_receipts'
require_relative 'portal_hours'

module Wasalx
  # Reply targets are native Slas matched to teams by one condition on the ticket group.
  class PortalTargets
    include PortalSetupOperation
    TARGET_WRITES = %w[TARGET_CREATE TARGET_SAVE TARGET_DELETE].freeze
    PERMISSION = 'admin.sla'.freeze
    PortalSetupReceipts.register(TARGET_WRITES, permission: PERMISSION)
    TIMES = { 'first_reply_minutes' => :first_response_time, 'update_minutes' => :update_time, 'close_minutes' => :solution_time }.freeze
    MAX_MINUTES = 525_600

    def call
      case @kind
      when 'TARGET_LIST' then list
      when *TARGET_WRITES then mutate
      else raise ArgumentError
      end
    end

    private

    def list
      authorize!
      keys!(%w[cursor limit])
      rows, next_cursor = page(Sla)
      calendars = Calendar.where(id: rows.map(&:calendar_id)).pluck(:id, :name).to_h
      { items: rows.map { |sla| summary(sla, calendars) }, next_cursor: next_cursor, can_manage: @actor.permissions?(PERMISSION) }
    end

    def summary(sla, calendars)
      teams = team_ids(sla)
      { id: sla.id.to_s, name: sla.name, hours_id: sla.calendar_id.to_s, hours_name: calendars[sla.calendar_id].to_s,
        **TIMES.to_h { |key, column| [key.to_sym, sla[column]&.positive? ? sla[column] : nil] },
        team_ids: teams || [], editable: !teams.nil?, version: version(sla) }
    end

    def version(sla)
      digest_version([sla.id, sla.name, sla.calendar_id, sla.condition.to_h, sla.first_response_time, sla.response_time, sla.update_time, sla.solution_time])
    end

    # nil means the native rule says more than this screen can show, so it is never overwritten.
    # An empty list is a native rule without a condition: it applies to every other team.
    def team_ids(sla)
      return unless sla.response_time.nil?
      condition = sla.condition.to_h
      return [] if condition.empty?
      rule = condition['ticket.group_id']
      return unless condition.length == 1 && rule.is_a?(Hash) && rule.keys.map(&:to_s).sort == %w[operator value] && rule['operator'] == 'is'
      ids = Array(rule['value']).map(&:to_s)
      return unless ids.any? && ids.all? { |id| id.match?(/\A[1-9][0-9]{0,15}\z/) }
      known = Group.where(id: ids).pluck(:id).map(&:to_s)
      known if known.any?
    end

    def mutate
      fields = %w[name hours_id team_ids] + TIMES.keys
      case @kind
      when 'TARGET_CREATE' then exact_keys!(%w[operation_id] + fields)
      when 'TARGET_SAVE' then exact_keys!(%w[operation_id target_id expected_version] + fields)
      else exact_keys!(%w[operation_id target_id expected_version])
      end
      target_id = @kind == 'TARGET_CREATE' ? nil : id!(@input['target_id']).to_s
      apply!(target_id, permission: PERMISSION) do
        lock!(PortalHours::LOCK)
        sla = target_id && Sla.lock.find(target_id)
        raise Conflict if sla && (@input['expected_version'] != version(sla) || team_ids(sla).nil?)
        @kind == 'TARGET_DELETE' ? sla.destroy! : sla = write(sla)
        { target_id: sla.id.to_s }
      end
    end

    def write(sla)
      times = TIMES.to_h { |key, column| [column, minutes!(@input[key])] }
      raise ArgumentError if times.values.none?
      calendar = Calendar.lock.find(id!(@input['hours_id']))
      created = sla.nil?
      sla ||= Sla.new(created_by_id: @actor.id)
      sla.assign_attributes(name: text!(@input['name'], 150), calendar_id: calendar.id, condition: condition!(@input['team_ids']), updated_by_id: @actor.id, **times)
      sla.screen = created ? 'create' : 'edit'
      sla.save!
      sla
    end

    def minutes!(value)
      raise ArgumentError unless value.nil? || (value.is_a?(Integer) && (1..MAX_MINUTES).cover?(value))
      value
    end

    def condition!(value)
      raise ArgumentError unless value.is_a?(Array) && value.length <= 500 && value.uniq.length == value.length
      ids = value.map { |id| id!(id) }.sort
      raise ArgumentError unless Group.where(id: ids).pluck(:id).sort == ids
      return {} if ids.empty?
      { 'ticket.group_id' => { 'operator' => 'is', 'value' => ids.map(&:to_s) } }
    end
  end
end
