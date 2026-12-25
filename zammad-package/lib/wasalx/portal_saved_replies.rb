# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require 'cgi'
require_relative 'portal_setup_receipts'

module Wasalx
  # Saved replies are native text modules. Only the language needs a package-owned row.
  class PortalSavedReplies < PortalSetupAdministration
    PERMISSION = 'admin.text_module'.freeze
    LANGUAGES = %w[en ar].freeze
    BODY_LIMIT = 4096
    # Portal placeholders are stored in their native form so the native editor resolves them too.
    PLACEHOLDERS = { '{customer}' => '#{ticket.customer.fullname}', '{agent}' => '#{user.fullname}', '{case}' => '#{ticket.number}' }.freeze
    NATIVE_NAME = '\.(?:fullname|firstname\}\s+\#\{%<owner>s\.lastname|firstname|lastname)\}'.freeze
    NATIVE = {
      /\#\{ticket\.customer#{format(NATIVE_NAME, owner: 'ticket\.customer')}/ => '{customer}',
      /\#\{user#{format(NATIVE_NAME, owner: 'user')}/ => '{agent}',
      /\#\{ticket\.number\}/ => '{case}'
    }.freeze
    PortalSetupReceipts.register(%w[SAVED_REPLY_CREATE SAVED_REPLY_SAVE SAVED_REPLY_DELETE], permission: PERMISSION)

    def call
      case @kind
      when 'SAVED_REPLY_LIST' then list
      when 'SAVED_REPLY_CREATE'
        setup_write!(%w[name shortcut body language team_ids active]) { save!(TextModule.new(created_by_id: @actor.id)) }
      when 'SAVED_REPLY_SAVE'
        setup_write!(%w[reply_id expected_version name shortcut body language team_ids active]) { save!(current!) }
      when 'SAVED_REPLY_DELETE'
        setup_write!(%w[reply_id expected_version]) { current!.destroy!.id }
      else raise ArgumentError
      end
    end

    private

    # Managers see every reply in settings. Everyone else, and any composer that names a team, sees active usable ones.
    def list
      keys!(%w[query team_id cursor limit])
      manage = @actor.permissions?(PERMISSION)
      scope = TextModule.all
      if @input['team_id'] || !manage
        teams = @actor.group_ids_access('read')
        if @input['team_id']
          team = id!(@input['team_id'])
          raise Exceptions::Forbidden unless teams.include?(team)
          teams = [team]
        end
        usable = TextModule.left_outer_joins(:groups).where(groups: { id: [nil, *teams] }).select(:id)
        scope = scope.where(active: true, id: usable)
      end
      query = text!(@input.fetch('query', ''), 160, blank: true)
      unless query.empty?
        pattern = "%#{ActiveRecord::Base.sanitize_sql_like(query)}%"
        scope = scope.where('text_modules.name ILIKE :q OR text_modules.keywords ILIKE :q', q: pattern)
      end
      rows, next_cursor = page(scope.includes(:groups), 200)
      languages = WasalxSavedReplyLanguage.where(text_module_id: rows.map(&:id)).pluck(:text_module_id, :language).to_h
      { items: rows.map { |row| present(row, languages[row.id]) }, next_cursor: next_cursor, can_manage: manage }
    end

    def present(row, language)
      { id: row.id.to_s, name: row.name, shortcut: row.keywords.to_s, body: body(row)[0, BODY_LIMIT], language: language,
        team_ids: row.group_ids.sort.map(&:to_s), active: row.active, version: version(row, language) }
    end

    def language(row)
      WasalxSavedReplyLanguage.where(text_module_id: row.id).pick(:language)
    end

    def version(row, language)
      digest_version([row.id, row.name, row.keywords, row.content, row.active, row.group_ids.sort, language, row.updated_at.utc.iso8601(6)])
    end

    def current!
      row = TextModule.lock.find(id!(@input['reply_id']))
      raise Conflict unless @input['expected_version'] == version(row, language(row))
      row
    end

    def body(row)
      html = row.content.to_s.gsub(/\s+/, ' ').gsub(%r{<br\s*/?>|</(?:p|div|li|h[1-6]|blockquote|tr)>}i, "\n")
      text = CGI.unescapeHTML(ActionController::Base.helpers.strip_tags(html).gsub('&nbsp;', ' ')).tr("\u00a0", ' ').gsub(/ *\n */, "\n").strip
      NATIVE.reduce(text) { |value, (native, name)| value.gsub(native, name) }
    end

    def content(text)
      # The block element stops the native model from treating escaped text as plain text and escaping it twice.
      html = PLACEHOLDERS.reduce(CGI.escapeHTML(text)) { |value, (name, native)| value.gsub(name) { native } }
      "<div>#{html.gsub("\n", '<br>')}</div>"
    end

    def body!
      value = @input['body']
      raise ArgumentError unless value.is_a?(String) && value.length <= BODY_LIMIT && !value.strip.empty? && !value.match?(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/)
      value.gsub(/\r\n?/, "\n").strip
    end

    def save!(row)
      name = text!(@input['name'], 160)
      shortcut = text!(@input.fetch('shortcut', ''), 100, blank: true)
      language = @input['language']
      teams = @input.fetch('team_ids', [])
      raise ArgumentError unless (language.nil? || LANGUAGES.include?(language)) && teams.is_a?(Array) && teams.length <= 500
      teams = teams.map { |team| id!(team) }
      raise ArgumentError unless teams.uniq == teams && Group.where(id: teams).count == teams.length
      text = body!
      row.assign_attributes(name: name, keywords: shortcut, active: flag!(@input.fetch('active', true)), updated_by_id: @actor.id)
      # Keep native formatting when the visible text did not change.
      current = row.persisted? ? body(row) : nil
      unless current && current[0, BODY_LIMIT] == text
        # The portal only saw the start of a longer native text; saving it would drop the rest.
        raise ArgumentError if current && current.length > BODY_LIMIT
        row.content = content(text)
      end
      row.save!
      row.group_ids = teams
      WasalxSavedReplyLanguage.where(text_module_id: row.id).delete_all
      WasalxSavedReplyLanguage.create!(text_module_id: row.id, language: language) if language
      row.id
    end
  end
end
