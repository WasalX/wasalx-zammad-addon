# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
class AddWasalxConversationFields
  def self.up
    migration = ActiveRecord::Migration
    unless migration.table_exists?(:wasalx_conversation_fields)
      migration.create_table :wasalx_conversation_fields do |table|
        table.string :name, null: false
        table.string :kind, null: false
        table.jsonb :choices, null: false, default: []
        table.boolean :required, null: false, default: false
        table.boolean :active, null: false, default: true
        table.integer :created_by_id, null: false
        table.integer :updated_by_id, null: false
        table.timestamps null: false
      end
    end
    unless migration.table_exists?(:wasalx_conversation_field_values)
      # The database deletes answers with their ticket, including privacy erasure and user deletion.
      migration.create_table :wasalx_conversation_field_values do |table|
        table.references :ticket, null: false, index: false, foreign_key: { on_delete: :cascade }
        table.references :field, null: false, foreign_key: { to_table: :wasalx_conversation_fields, on_delete: :cascade }
        table.string :value, null: false
        table.integer :updated_by_id, null: false
        table.timestamps null: false
      end
      migration.add_index :wasalx_conversation_field_values, [:ticket_id, :field_id],
        unique: true, name: 'index_wasalx_conversation_field_value'
    end
    return if migration.table_exists?(:wasalx_saved_reply_languages)

    migration.create_table :wasalx_saved_reply_languages do |table|
      table.references :text_module, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      table.string :language, null: false
      table.timestamps null: false
    end
  end

  # Customer answers survive package removal; the foreign keys keep erasing them with their ticket.
  def self.down; end
end
