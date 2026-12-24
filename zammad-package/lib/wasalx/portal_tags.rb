# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require_relative 'portal_setup_receipts'

module Wasalx
  # Workspace tags are native Zammad tags, so rules and overviews keep working with them.
  class PortalTags < PortalSetupAdministration
    PERMISSION = 'admin.tag'.freeze
    PortalSetupReceipts.register(%w[TAG_CREATE TAG_SAVE TAG_DELETE], permission: PERMISSION)

    def call
      case @kind
      when 'TAG_LIST' then list
      when 'TAG_CREATE'
        setup_write!(%w[name]) { Tag::Item.create!(name: name!).id }
      when 'TAG_SAVE'
        setup_write!(%w[tag_id expected_version name]) do
          item = current!
          Tag::Item.rename(id: item.id, name: name!(item), updated_by_id: @actor.id)
          item.id
        end
      when 'TAG_DELETE'
        setup_write!(%w[tag_id expected_version]) do
          item = current!
          Tag::Item.remove(item.id)
          item.id
        end
      when 'CONVERSATION_TAGS_SAVE' then save_conversation
      else raise ArgumentError
      end
    end

    private

    def list
      keys!(%w[cursor limit])
      rows, next_cursor = page(Tag::Item.all, 500)
      used = Tag.where(tag_item_id: rows.map(&:id), tag_object_id: Tag::Object.where(name: 'Ticket').select(:id)).group(:tag_item_id).count
      { items: rows.map { |item| { id: item.id.to_s, name: item.name, used: used.fetch(item.id, 0), version: version(item) } },
        next_cursor: next_cursor, can_manage: @actor.permissions?(PERMISSION) }
    end

    def version(item)
      digest_version([item.id, item.name, item.updated_at.utc.iso8601(6)])
    end

    def current!
      item = Tag::Item.lock.find(id!(@input['tag_id']))
      raise Conflict unless @input['expected_version'] == version(item)
      item
    end

    def name!(current = nil)
      name = text!(@input['name'], 100)
      raise ArgumentError if name.match?(/[,*]/)
      # Native rename silently merges two tags that share a name; never do that from here.
      same = Tag::Item.where(name_downcase: name.downcase)
      same = same.where.not(id: current.id) if current
      raise Conflict if same.exists?
      name
    end

    def save_conversation
      tags = @input['tags']
      raise ArgumentError unless tags.is_a?(Array) && tags.length <= 50 && tags.uniq == tags &&
        tags.all? { |tag| tag.is_a?(String) && tag.length.between?(1, 250) }
      changed = nil
      result = ticket_write!(%w[tags]) do |ticket|
        changed = ticket
        # Native updates create unknown tags; hold the existing rows so a parallel delete cannot bring one back.
        raise ArgumentError unless Tag::Item.where(name: tags).lock('FOR SHARE').pluck(:name).sort == tags.sort
        ticket.tag_update(tags, @actor.id)
      end
      ticket = (changed || Ticket.find(id!(@input['ticket_id']))).reload
      # The change moves the native ticket version that the next reply or update must quote.
      result.merge(tags: ticket.tag_list, updated_at: ticket.updated_at.utc.iso8601(6))
    end
  end
end
