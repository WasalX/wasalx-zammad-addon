# SPDX-License-Identifier: AGPL-3.0-only

# Copyright (c) 2026 WasalX
class MaterializeGenericHandoffAttributes
  ATTRIBUTES = %w[wasalx_channel wasalx_conversation_id wasalx_message_id].freeze

  def self.up
    UserInfo.current_user_id = 1
    ATTRIBUTES.each do |name|
      attribute = ObjectManager::Attribute.get(object: 'Ticket', name: name)
      raise "Missing WasalX Object Manager attribute: #{name}" if attribute.nil?

      unless Ticket.column_names.include?(name)
        ActiveRecord::Migration.add_column(Ticket.table_name, name, :string, limit: 512, null: true)
      end

      attribute.update!(to_create: false, to_migrate: false, to_delete: false, to_config: false)
    end

    Ticket.reset_column_information
    missing = ATTRIBUTES - Ticket.column_names
    raise "WasalX generic handoff columns were not materialized: #{missing.join(', ')}" if missing.any?
  end

  def self.down; end
end
