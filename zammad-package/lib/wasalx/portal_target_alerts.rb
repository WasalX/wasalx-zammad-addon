# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require_relative 'portal_setup_operation'
require_relative 'portal_setup_receipts'

module Wasalx
  # Who hears about a reply target before and after it is missed, for the whole workspace. Off until it is saved.
  class PortalTargetAlerts
    include PortalSetupOperation
    PERMISSION = 'admin.sla'.freeze
    PortalSetupReceipts.register(%w[TARGET_ALERTS_SAVE], permission: PERMISSION)
    MAX_MINUTES = 1440

    def call
      case @kind
      when 'TARGET_ALERTS_SHOW' then show
      when 'TARGET_ALERTS_SAVE' then save
      else raise ArgumentError
      end
    end

    private

    def show
      authorize!
      exact_keys!([])
      row = current
      team = row.missed_group_id && Group.find_by(id: row.missed_group_id)
      { warn_minutes: row.warn_minutes, missed_team_id: team&.id&.to_s, missed_team_name: team&.name,
        version: row.version.to_s, can_manage: @actor.permissions?(PERMISSION) }
    end

    def current
      WasalxTargetAlertSetting.find_or_initialize_by(name: 'default')
    end

    def save
      exact_keys!(%w[operation_id expected_version warn_minutes missed_team_id])
      minutes = @input['warn_minutes']
      raise ArgumentError unless minutes.nil? || (minutes.is_a?(Integer) && (1..MAX_MINUTES).cover?(minutes))
      team_id = @input['missed_team_id'] && id!(@input['missed_team_id'])
      apply!(nil, permission: PERMISSION) do
        lock!('portal-target-alerts')
        row = current
        raise Conflict unless @input['expected_version'] == row.version.to_s
        raise ArgumentError unless team_id.nil? || Group.find_by(id: team_id)
        # Targets that were missed before anyone was told about misses stay quiet.
        since = row.missed_group_id ? row.missed_since : Time.now.utc
        row.assign_attributes(warn_minutes: minutes, missed_group_id: team_id, missed_since: team_id && since,
          version: row.version + 1, updated_by_id: @actor.id)
        row.save!
        { version: row.version.to_s }
      end
    end
  end
end
