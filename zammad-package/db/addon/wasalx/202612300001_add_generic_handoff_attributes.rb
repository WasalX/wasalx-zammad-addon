# SPDX-License-Identifier: AGPL-3.0-only

# Copyright (c) 2026 WasalX
# Generic channel identity is additive. Legacy group fields stay authoritative
# for existing WhatsApp tickets and continue to drive the compatibility path.
class AddGenericHandoffAttributes
  ATTRIBUTES = {
    wasalx_channel: 'WasalX channel',
    wasalx_conversation_id: 'WasalX conversation ID',
    wasalx_message_id: 'WasalX message ID'
  }.freeze

  def self.up
    UserInfo.current_user_id = 1
    ATTRIBUTES.each do |name, display|
      ObjectManager::Attribute.add(
        force: true, object: 'Ticket', name: name.to_s, display: display, data_type: 'input',
        data_option: { type: 'text', maxlength: 512, null: true, translate: false }, editable: false,
        active: true, screens: { create: { '-all-' => { shown: false, required: false } },
                                edit: { '-all-' => { shown: false, required: false } },
                                view: { '-all-' => { shown: true } } },
        to_create: false, to_migrate: false, to_delete: false, position: 9897,
        created_by_id: 1, updated_by_id: 1
      )
    end
  end

  def self.down
    ATTRIBUTES.each_key do |name|
      ObjectManager::Attribute.get(object: 'Ticket', name: name.to_s)&.update(active: false)
    end
  end
end
