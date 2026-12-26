# SPDX-License-Identifier: AGPL-3.0-only
class AddWasalxTargetAlerts
  # Copyright (c) 2026 WasalX
  METHOD = 'WasalxTargetAlertJob.perform_now'.freeze

  def self.up
    unless ActiveRecord::Migration.table_exists?(:wasalx_target_alert_settings)
      ActiveRecord::Migration.create_table :wasalx_target_alert_settings do |table|
        table.string :name, null: false, default: 'default'
        table.integer :warn_minutes
        table.integer :missed_group_id
        table.datetime :missed_since
        table.integer :version, null: false, default: 0
        table.bigint :updated_by_id, null: false
        table.timestamps null: false
      end
      ActiveRecord::Migration.add_index :wasalx_target_alert_settings, :name, unique: true
    end
    unless ActiveRecord::Migration.table_exists?(:wasalx_target_alerts)
      # IDs and times only. No foreign key: the alert of a deleted ticket still has to be closed.
      ActiveRecord::Migration.create_table :wasalx_target_alerts do |table|
        table.integer :ticket_id, null: false
        table.string :kind, null: false
        table.datetime :escalation_at, precision: 3, null: false
        table.boolean :active, null: false, default: true
        table.timestamps null: false
      end
      # One alert of each kind for one escalation time, even when jobs repeat or a worker stops.
      ActiveRecord::Migration.add_index :wasalx_target_alerts, %i[ticket_id kind escalation_at], unique: true
      ActiveRecord::Migration.add_index :wasalx_target_alerts, %i[active updated_at]
    end
    UserInfo.current_user_id = 1
    Scheduler.create_if_not_exists(name: 'Send WasalX reply target alerts.', method: METHOD, period: 1.minute, prio: 2,
      active: true, updated_by_id: 1, created_by_id: 1)
  end

  # Keep the once-only fences after package removal.
  def self.down
    Scheduler.find_by(method: METHOD)&.update(active: false, updated_by_id: 1)
  end
end
