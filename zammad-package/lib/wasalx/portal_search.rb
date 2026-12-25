# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require_relative 'portal_conversations'

module Wasalx
  # One search over messages, cases and files. Cases keep the native read scope;
  # group chats arrive already authorized by the control API.
  class PortalSearch < PortalConversations
    INPUT = %w[query type team_id tag days limit].freeze
    TYPES = %w[conversations cases files].freeze
    DAYS = [7, 30, 90, 365].freeze
    # Files of other teams are skipped, so the search reads on in batches.
    FILE_BATCH = 500
    FILE_BATCHES = 10
    SNIPPET_LEAD = 40

    def call(group_workspace)
      validate!
      groups = tag ? { 'items' => [], 'files' => [], 'covered' => [] } : group_workspace.search(group_request)
      @covered = groups.fetch('covered').map { |row| "#{row.fetch('connection_id')} #{row.fetch('external_group_id')}" }
      native = bounded { { 'conversations' => conversation_rows, 'cases' => case_rows, 'files' => file_rows } }
      result = {
        'conversations' => newest(native['conversations'] + groups.fetch('items').map { |row| group_conversation(row) }),
        'cases' => native['cases'],
        'files' => newest(native['files'] + groups.fetch('files').map { |row| group_file(row) })
      }
      result.transform_values { |rows| rows.first(limit) }.merge('more' => result.transform_values { |rows| rows.length > limit })
    end

    private

    def validate!
      raise ArgumentError unless (@input.keys - INPUT).empty?
      raise ArgumentError unless @input['query'].is_a?(String) && (2..160).cover?(query.to_s.length) && !@input['query'].match?(/[[:cntrl:]]/)
      raise ArgumentError unless [nil, *TYPES].include?(@input['type']) && [nil, *DAYS].include?(@input['days'])
      raise ArgumentError unless limit.is_a?(Integer) && (1..100).cover?(limit)
      raise ArgumentError if @input.key?('team_id') && !(@input['team_id'].is_a?(String) && @input['team_id'].match?(/\A[1-9][0-9]{0,15}\z/))
      value = @input['tag']
      raise ArgumentError unless value.nil? || value.is_a?(String) && value.length <= 160 && !value.match?(/[[:cntrl:]]/)
    end

    def limit
      @input.fetch('limit', 5)
    end

    def wanted?(type)
      [nil, type].include?(@input['type'])
    end

    def since
      return unless @input['days']
      @since ||= Time.now.utc - (@input['days'] * 86_400)
    end

    def group_request
      request = { query: query, limit: limit + 1, conversations: wanted?('conversations'), files: wanted?('files') }
      request[:team_id] = @input['team_id'] if @input['team_id']
      request[:since] = since.iso8601(6) if since
      request
    end

    def newest(rows)
      rows.each_with_index.sort do |(left, left_index), (right, right_index)|
        order = right[:at] <=> left[:at]
        order.zero? ? left_index <=> right_index : order
      end.map(&:first)
    end

    def searchable
      scope = readable
      scope = scope.where(group_id: @input['team_id'].to_i) if @input['team_id']
      scope = scope.where(id: Tag.where(tag_object_id: tag_object_id, tag_item_id: Tag::Item.where(name_downcase: tag.downcase).select(:id)).select(:o_id)) if tag
      scope
    end

    # Private chats and email, by customer, subject or message. A visible group chat stands for its own cases.
    def conversation_rows
      return [] unless wanted?('conversations')
      limit_next_query!
      scope = searchable.joins(last_message_sql).joins("LEFT JOIN (#{matching_messages.to_sql}) matched ON matched.ticket_id = tickets.id")
      scope = scope.where("NOT (#{WHATSAPP} AND NOT #{DIRECT} AND #{GROUP_REFERENCE} IN (?))", @covered) if @covered.any?
      named = 'tickets.title ILIKE :q OR tickets.customer_id IN (:customers)'
      named = "(#{named}) AND #{LAST_AT} >= :since" if since
      scope = scope.where("matched.article_id IS NOT NULL OR (#{named})", q: pattern, customers: matching_customers.select(:id), since: since)
      # A message that matches dates the row; a name or subject uses the last message.
      found = scope.joins('LEFT JOIN ticket_articles matching ON matching.id = matched.article_id')
        .order(Arel.sql("COALESCE(matching.created_at, #{LAST_AT}) DESC, tickets.id DESC")).limit(limit + 1)
        .pluck(Arel.sql('tickets.id'), Arel.sql('matched.article_id'), Arel.sql("COALESCE(matching.created_at, #{LAST_AT})"))
      describe_conversations(found)
    end

    def describe_conversations(found)
      ids = found.map(&:first)
      tickets = Ticket.where(id: ids).includes(:customer).index_by(&:id)
      texts = message_texts(found.filter_map { |row| row[1] })
      emails = email_ids(ids)
      found.filter_map do |id, article_id, at|
        ticket = tickets[id]
        next unless ticket
        { kind: conversation_kind(ticket, emails.include?(id)), id: id.to_s, ticket_number: ticket.number,
          name: ticket.customer&.fullname.presence || ticket.title, text: snippet(texts[article_id]) || preview_text(ticket.title),
          message_id: nil, at: at.utc.iso8601(6) }
      end
    end

    def conversation_kind(ticket, email)
      return email ? 'email' : 'other' if ticket.wasalx_connection_id.blank?
      ticket.wasalx_bot_conversation.to_s == 'true' || ticket.wasalx_bot_state.present? ? 'private' : 'other'
    end

    # Markup is not text: a search for "div" must not find every email.
    def matching_messages
      scope = Ticket::Article.where(internal: false, sender_id: [sender_id('Customer'), sender_id('Agent')]).where('ticket_articles.body ILIKE ?', pattern)
        .where("ticket_articles.content_type <> 'text/html' OR regexp_replace(ticket_articles.body, '<[^>]*>', '', 'g') ILIKE ?", pattern)
      scope = scope.where('ticket_articles.created_at >= ?', since) if since
      scope.group(:ticket_id).select('ticket_articles.ticket_id, MAX(ticket_articles.id) AS article_id')
    end

    def message_texts(ids)
      return {} if ids.empty?
      Ticket::Article.where(id: ids).pluck(:id, :content_type, :body).to_h do |id, content_type, body|
        [id, content_type == 'text/html' ? CGI.unescapeHTML(ActionController::Base.helpers.strip_tags(body.to_s)) : body]
      end
    end

    # Cases by number, subject or the answer to a conversation field.
    def case_rows
      return [] unless wanted?('cases')
      limit_next_query!
      fields = WasalxConversationFieldValue.where('value ILIKE ?', pattern).select(:ticket_id)
      scope = searchable.joins(last_message_sql).where('tickets.number ILIKE :q OR tickets.title ILIKE :q OR tickets.id IN (:fields)', q: pattern, fields: fields)
      scope = scope.where("#{LAST_AT} >= ?", since) if since
      scope.includes(:group, :customer, state: :state_type).order(Arel.sql("#{LAST_AT} DESC, tickets.id DESC")).limit(limit + 1).map do |ticket|
        { ticket_number: ticket.number, title: ticket.title, team: ticket.group.name, state: ticket.state.name, closed: closed?(ticket) }
      end
    end

    def file_rows
      return [] unless wanted?('files')
      found = []
      before = nil
      FILE_BATCHES.times do
        limit_next_query!
        batch = matching_files(before)
        found.concat(readable_files(batch))
        break if found.length > limit || batch.length < FILE_BATCH
        before = batch.last.first
      end
      found.first(limit + 1)
    end

    def matching_files(before)
      scope = Store.where(store_object_id: Store::Object.lookup(name: 'Ticket::Article')&.id).where('stores.filename ILIKE ?', pattern)
      scope = scope.where('stores.created_at >= ?', since) if since
      scope = scope.where('stores.id < ?', before) if before
      scope.order(id: :desc).limit(FILE_BATCH).pluck(:id, :o_id, :filename, :created_at)
    end

    def readable_files(batch)
      return [] if batch.empty?
      articles = Ticket::Article.where(id: batch.map { |row| row[1].to_i }.uniq).pluck(:id, :ticket_id).to_h
      tickets = searchable.where(id: articles.values.uniq).includes(:customer).index_by(&:id)
      batch.filter_map do |_id, article_id, filename, at|
        ticket = tickets[articles[article_id.to_i]]
        next unless ticket
        { filename: filename, kind: 'case', id: ticket.id.to_s, ticket_number: ticket.number, message_id: nil,
          name: ticket.customer&.fullname.presence || ticket.title, at: at.utc.iso8601(6) }
      end
    end

    def group_conversation(row)
      text = snippet(row['text'])
      text = "#{row['author']}: #{text}" if text && row['author'].present?
      { kind: 'group', id: row.fetch('id'), ticket_number: nil, name: row.fetch('name'), text: text, message_id: row['message_id'], at: row.fetch('at') }
    end

    def group_file(row)
      { filename: row.fetch('filename'), kind: 'group', id: row.fetch('id'), ticket_number: nil, message_id: row['message_id'],
        name: row.fetch('name'), at: row.fetch('at') }
    end

    # One line around the first match, so the reader sees why it was found.
    def snippet(value)
      text = value.to_s.gsub(/[[:cntrl:][:space:]]+/, ' ').strip
      return preview_text(text) if text.length <= PREVIEW_LIMIT
      at = text.downcase.index(query.downcase) || 0
      return preview_text(text) if at <= SNIPPET_LEAD
      start = text.rindex(' ', at - SNIPPET_LEAD) || (at - SNIPPET_LEAD)
      preview_text("…#{text[start..].lstrip}")
    end
  end
end
