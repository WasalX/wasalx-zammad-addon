# SPDX-License-Identifier: AGPL-3.0-only
class AddWasalxCustomerRatings
  # Copyright (c) 2026 WasalX
  def self.up
    unless ActiveRecord::Migration.table_exists?(:wasalx_rating_settings)
      ActiveRecord::Migration.create_table :wasalx_rating_settings do |table|
        table.string :name, null: false, default: 'default'
        table.boolean :enabled, null: false, default: false
        table.string :question_en, limit: 500, null: false
        table.string :question_ar, limit: 500, null: false
        table.integer :delay_minutes, null: false, default: 0
        table.jsonb :team_ids, null: false, default: []
        table.integer :version, null: false, default: 1
        table.bigint :updated_by_id, null: false
        table.timestamps null: false
      end
      ActiveRecord::Migration.add_index :wasalx_rating_settings, :name, unique: true
    end
    return if ActiveRecord::Migration.table_exists?(:wasalx_rating_requests)

    ActiveRecord::Migration.create_table :wasalx_rating_requests do |table|
      table.references :ticket, null: false, type: :integer, index: false
      table.string :close_key, null: false
      table.string :state, null: false, default: 'PENDING'
      table.integer :group_id, null: false
      table.integer :owner_id
      table.integer :closed_by_id, null: false
      table.bigint :article_id
      table.datetime :asked_at
      table.integer :score
      table.datetime :answered_at
      table.string :answer_sha256, limit: 64
      table.timestamps null: false
    end
    # One question for one ticket close, even when jobs repeat or a worker stops.
    ActiveRecord::Migration.add_index :wasalx_rating_requests, %i[ticket_id close_key], unique: true
    ActiveRecord::Migration.add_index :wasalx_rating_requests, :article_id, unique: true
    ActiveRecord::Migration.add_index :wasalx_rating_requests, %i[group_id answered_at]
    # Answers are customer data: every ticket or customer erasure removes them in the same transaction.
    ActiveRecord::Migration.add_foreign_key :wasalx_rating_requests, :tickets, on_delete: :cascade
  end

  # Keep the once-only fences after package removal.
  def self.down; end
end
