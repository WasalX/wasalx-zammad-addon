# SPDX-License-Identifier: AGPL-3.0-only
class AddWasalxAvailabilities
# Copyright (c) 2026 WasalX
  def self.up
    return if ActiveRecord::Migration.table_exists?(:wasalx_availabilities)

    ActiveRecord::Migration.create_table :wasalx_availabilities do |table|
      table.bigint :user_id, null: false
      table.boolean :available, null: false, default: true
      table.timestamp :changed_at, null: false
      table.timestamps null: false
    end
    ActiveRecord::Migration.add_index :wasalx_availabilities, :user_id, unique: true
    # The current state belongs to the account and disappears with it.
    ActiveRecord::Migration.add_foreign_key :wasalx_availabilities, :users, on_delete: :cascade
  end

  def self.down; end
end
