# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require 'date'
require_relative 'portal_setup_receipts'

module Wasalx
  # Package-owned conversation fields; native object attributes would need schema migrations at run time.
  class PortalFields < PortalSetupAdministration
    PERMISSION = 'admin.object'.freeze
    TYPES = %w[text choice date].freeze
    MAXIMUM = 50
    PortalSetupReceipts.register(%w[FIELD_CREATE FIELD_SAVE FIELD_DELETE], permission: PERMISSION)

    # Privacy export of one conversation, including answers to fields that are no longer active.
    def self.export(ticket_id)
      values = WasalxConversationFieldValue.where(ticket_id: ticket_id).order(:field_id).to_a
      fields = WasalxConversationField.where(id: values.map(&:field_id)).index_by(&:id)
      values.map { |row| { name: fields.fetch(row.field_id).name, value: row.value } }
    end

    def call
      case @kind
      when 'FIELD_LIST' then list
      when 'FIELD_CREATE'
        setup_write!(%w[name type choices required active]) do
          raise Conflict if WasalxConversationField.count >= MAXIMUM
          WasalxConversationField.create!(attributes!.merge(created_by_id: @actor.id)).id
        end
      when 'FIELD_SAVE'
        setup_write!(%w[field_id expected_version name type choices required active]) do
          field = current!
          attributes = attributes!(field)
          raise Conflict if attributes[:kind] != field.kind && WasalxConversationFieldValue.where(field_id: field.id).exists?
          field.update!(attributes)
          field.id
        end
      when 'FIELD_DELETE'
        setup_write!(%w[field_id expected_version]) { current!.destroy!.id }
      when 'CONVERSATION_FIELDS_SHOW'
        keys!(%w[ticket_id])
        { values: values(ticket!) }
      when 'CONVERSATION_FIELDS_SAVE' then save_conversation
      else raise ArgumentError
      end
    end

    private

    def list
      keys!([])
      manage = @actor.permissions?(PERMISSION)
      fields = WasalxConversationField.order(:id)
      fields = fields.where(active: true) unless manage
      { items: fields.to_a.map do |field|
          { id: field.id.to_s, name: field.name, type: field.kind, choices: field.choices, required: field.required,
            active: field.active, version: version(field) }
        end, can_manage: manage }
    end

    def version(field)
      digest_version([field.id, field.name, field.kind, field.choices, field.required, field.active, field.updated_at.utc.iso8601(6)])
    end

    def current!
      field = WasalxConversationField.lock.find(id!(@input['field_id']))
      raise Conflict unless @input['expected_version'] == version(field)
      field
    end

    def attributes!(current = nil)
      name = text!(@input['name'], 100)
      same = WasalxConversationField.where('LOWER(name) = LOWER(?)', name)
      same = same.where.not(id: current.id) if current
      raise Conflict if same.exists?
      type = @input['type']
      choices = @input.fetch('choices', [])
      raise ArgumentError unless TYPES.include?(type) && choices.is_a?(Array) && choices.length <= 100
      choices = choices.map { |choice| text!(choice, 160) }
      raise ArgumentError unless choices.uniq == choices && choices.any? == (type == 'choice')
      { name: name, kind: type, choices: choices, required: flag!(@input.fetch('required', false)),
        active: flag!(@input.fetch('active', true)), updated_by_id: @actor.id }
    end

    def values(ticket)
      active = WasalxConversationField.where(active: true).select(:id)
      WasalxConversationFieldValue.where(ticket_id: ticket.id, field_id: active).pluck(:field_id, :value).to_h.transform_keys(&:to_s)
    end

    # Only the fields that are sent change; an empty value clears an optional field.
    def save_conversation
      input = @input['values']
      raise ArgumentError unless input.is_a?(Hash) && input.length <= MAXIMUM
      ids = input.keys.map { |key| id!(key) }
      ticket_write!(%w[values]) do |ticket|
        fields = WasalxConversationField.where(id: ids, active: true).lock('FOR SHARE').to_a
        raise ArgumentError unless fields.length == ids.length
        saved = WasalxConversationFieldValue.where(ticket_id: ticket.id, field_id: ids).to_a.to_h { |row| [row.field_id, row] }
        fields.each do |field|
          row = saved[field.id]
          value = text!(input.fetch(field.id.to_s), 500, blank: true)
          next if row&.value == value
          if value.empty?
            raise ArgumentError if field.required
            row&.destroy!
          else
            valid!(field, value)
            row ||= WasalxConversationFieldValue.new(ticket_id: ticket.id, field_id: field.id)
            row.update!(value: value, updated_by_id: @actor.id)
          end
        end
      end
    end

    def valid!(field, value)
      raise ArgumentError if field.kind == 'choice' && !field.choices.include?(value)
      return unless field.kind == 'date'
      raise ArgumentError unless value.match?(/\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/) && Date.iso8601(value)
    end
  end
end
