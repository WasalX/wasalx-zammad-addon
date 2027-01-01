# SPDX-License-Identifier: AGPL-3.0-only
require 'base64'
# Copyright (c) 2026 WasalX
require 'cgi'
require 'json'
require 'time'
require_relative 'portal_delegation'
require_relative 'portal_mail_delivery'
require_relative 'query_deadline'

module Wasalx
  # One staff inbox over native cases and WhatsApp group chats. Cases keep the
  # native read scope; group chats arrive already authorized by the control API.
  class PortalConversations
    include QueryDeadline
    COUNT_LIMIT = 1000
    UNREAD_LIMIT = 100
    PREVIEW_LIMIT = 160
    FILTERS = %w[view unassigned kind channel closed team_id connection_id tag query cursor limit].freeze
    OPEN_TYPES = ['new', 'open', 'pending reminder', 'pending action'].freeze
    STAMP = /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z\z/
    CHANNEL_KEY = /\A[A-Z][A-Z0-9_]{0,63}\z/
    EMAIL_CHANNEL = 'EMAIL'.freeze
    WHATSAPP_CHANNEL = 'WHATSAPP'.freeze
    # Match String#strip and ASCII upcasing even on databases with a different locale.
    CHANNEL_SQL = %q{UPPER(BTRIM(tickets.wasalx_channel, E' \t\n\r\f\013') COLLATE "C")}.freeze
    GENERIC_CHANNEL_SQL = "(COALESCE(#{CHANNEL_SQL}, '') <> '')".freeze
    WHATSAPP_CHANNEL_SQL = "COALESCE(#{CHANNEL_SQL}, '') IN ('', '#{WHATSAPP_CHANNEL}')".freeze
    WHATSAPP = "(COALESCE(tickets.wasalx_connection_id, '') <> '' AND #{WHATSAPP_CHANNEL_SQL})".freeze
    DIRECT = "(COALESCE(tickets.wasalx_bot_conversation, '') = 'true' OR COALESCE(tickets.wasalx_bot_state, '') <> '')".freeze
    GROUP_REFERENCE = "(COALESCE(tickets.wasalx_connection_id, '') || ' ' || COALESCE(tickets.wasalx_group_id, ''))".freeze
    LAST_AT = 'COALESCE(last_message.created_at, tickets.created_at)'.freeze
    WAITING_SINCE = 'first_unanswered.created_at'.freeze

    def initialize(actor:, input: {})
      @actor = actor
      @input = input
    end

    def list(group_workspace)
      validate!
      native = @input['kind'] != 'group'
      groups = group_page(group_workspace)
      @connections = groups.fetch('connections').to_h { |row| [row.fetch('id'), row.fetch('name')] }
      @covered = groups.fetch('covered').map { |row| "#{row.fetch('connection_id')} #{row.fetch('external_group_id')}" }
      tickets, ticket_counts = native ? bounded { [ticket_page, ticket_counts_page] } : [[], {}]
      rows = merge(tickets, groups.fetch('items'))
      page = rows.first(limit)
      ticket_items = describe_tickets(page.filter_map { |row| row[:value] if row[:source] == 'ticket' })
      teams = team_names(page.filter_map { |row| row[:value]['team_id'] if row[:source] == 'group' })
      counts = %w[waiting mine all].to_h do |view|
        [view, [ticket_counts.fetch(view, 0) + groups.fetch('counts').fetch(view), COUNT_LIMIT].min]
      end
      { items: page.filter_map { |row| row[:source] == 'ticket' ? ticket_items[row[:id]] : group_item(row[:value], teams) },
        next_cursor: rows.length > limit ? encode_cursor(page.last) : nil, counts: counts }
    end

    # Additional SHOW fields. The control API owns the WhatsApp reply window.
    def detail(ticket)
      whatsapp = whatsapp_ticket?(ticket)
      context = whatsapp ? whatsapp_context(ticket) : {}
      { waiting_since: closed?(ticket) ? nil : waiting([ticket.id]).dig(ticket.id, :since), window_expires_at: context['service_window_expires_at'],
        connection_id: whatsapp ? ticket.wasalx_connection_id.presence : nil, connection_name: context['connection_name'],
        bot: whatsapp && bot?(ticket), tags: tags([ticket.id]).fetch(ticket.id, []),
        customer_phone: ticket.customer&.mobile.presence || ticket.customer&.phone.presence,
        customer_email: ticket.customer&.email.presence }
    end

    # Current state per staff or bot message. The control API owns the state after it
    # accepts a message; before that only the native article knows.
    def delivery_states(ticket, articles)
      return {} unless whatsapp_ticket?(ticket)
      sent = articles.select { |article| !article.internal && article.sender&.name == 'Agent' }
      return {} if sent.empty?
      known = begin
        query = { article_ids: sent.map { |article| article.id.to_s }.join(',') }.to_query
        Client.get("/internal/v1/zammad/tickets/#{Integer(ticket.id)}/deliveries?#{query}", scope: 'zammad:context')
          .fetch('items').to_h { |row| [row.fetch('article_id'), row.fetch('state')] }
      rescue Client::RequestFailed
        nil
      end
      sent.to_h { |article| [article.id.to_s, known&.fetch(article.id.to_s, nil) || native_delivery_state(article, known)] }
    end

    def bot?(ticket)
      %w[BOT ACTION_PENDING].include?(ticket.wasalx_bot_state.to_s) && ticket.wasalx_bot_keep_open.to_s != 'true'
    end

    private

    def native_delivery_state(article, known)
      data = PortalMailDelivery.preferences(article)
      return nil if !article.wasalx_agent_outbound? || data['wasalx_imported'] == true
      return 'FAILED' if data['wasalx_delivery_state'] == 'FAILED_TERMINAL'
      known && data['wasalx_delivery_id'].blank? ? 'QUEUED' : 'UNKNOWN'
    end

    def validate!
      raise ArgumentError unless (@input.keys - FILTERS).empty? && %w[all waiting mine].include?(@input['view'])
      raise ArgumentError unless %w[unassigned closed].all? { |key| [nil, true, false].include?(@input[key]) }
      raise ArgumentError unless [nil, 'private', 'group', 'email'].include?(@input['kind'])
      raise ArgumentError if @input.key?('channel') && !(@input['channel'].is_a?(String) && CHANNEL_KEY.match?(@input['channel']))
      raise ArgumentError unless limit.is_a?(Integer) && (1..100).cover?(limit)
      raise ArgumentError if @input.key?('team_id') && !(@input['team_id'].is_a?(String) && @input['team_id'].match?(/\A[1-9][0-9]{0,15}\z/))
      raise ArgumentError if @input.key?('connection_id') && !(@input['connection_id'].is_a?(String) && PortalDelegation::UUID.match?(@input['connection_id']))
      %w[tag query].each do |key|
        value = @input[key]
        raise ArgumentError unless value.nil? || value.is_a?(String) && value.length <= 160 && !value.match?(/[[:cntrl:]]/)
      end
      cursor
    end

    def limit
      @input.fetch('limit', 50)
    end

    def closed_view?
      @input['closed'] == true
    end

    def closed?(ticket)
      ticket.state.state_type.name == 'closed'
    end

    def query
      @input['query'].to_s.strip.presence
    end

    def tag
      @input['tag'].to_s.strip.presence
    end

    def cursor
      return nil unless @input['cursor']
      @cursor ||= begin
        raise ArgumentError unless @input['cursor'].is_a?(String) && @input['cursor'].length <= 200
        values = JSON.parse(Base64.urlsafe_decode64(@input['cursor']))
        order = values.first == 'waiting' ? values.shift : nil
        raise ArgumentError if order && @input['view'] != 'waiting'
        at, source, id = values
        valid = at.is_a?(String) && STAMP.match?(at) && id.is_a?(String) &&
          (source == 'ticket' ? id.match?(/\A[1-9][0-9]{0,15}\z/) : source == 'group' && PortalDelegation::UUID.match?(id))
        raise ArgumentError unless valid
        Time.iso8601(at)
        { at: at, source: source, id: id, order: order }
      rescue JSON::ParserError, TypeError, NoMethodError
        raise ArgumentError
      end
    end

    def encode_cursor(row)
      Base64.urlsafe_encode64(JSON.generate([*('waiting' if longest_wait?), row[:at], row[:source], row[:id]]), padding: false)
    end

    # The waiting view starts with the longest wait; every other list starts with the last message.
    # A cursor continues the order of its first page, also one from before this order existed.
    def longest_wait?
      return false if closed_view? || @input['view'] != 'waiting' || @wait_order_unknown
      cursor.nil? || cursor[:order] == 'waiting'
    end

    # At one instant cases come before group chats, so both sources share one order.
    def merge(tickets, groups)
      rows = tickets.map { |id, at| { source: 'ticket', id: id.to_s, at: at, value: id } } +
        groups.map { |group| { source: 'group', id: group.fetch('id'), at: group.fetch(longest_wait? ? 'waiting_since' : 'last_at'), value: group } }
      rows.each_with_index.sort do |(left, left_index), (right, right_index)|
        order = longest_wait? ? left[:at] <=> right[:at] : right[:at] <=> left[:at]
        order = right[:source] <=> left[:source] if order.zero?
        order.zero? ? left_index <=> right_index : order
      end.map(&:first)
    end

    # Group chats have no tags and never close. Their identities and the number names are needed for every list.
    def group_page(group_workspace)
      matching = tag.nil? && [nil, 'group'].include?(@input['kind']) && [nil, WHATSAPP_CHANNEL].include?(@input['channel'])
      request = { limit: matching ? (closed_view? ? 1 : limit + 1) : 0, view: @input['view'].upcase, unassigned: @input['unassigned'] == true }
      request[:team_id] = @input['team_id'] if @input['team_id']
      request[:connection_id] = @input['connection_id'] if @input['connection_id']
      request[:query] = query if query
      request[:owned] = owned_group_references if matching
      request[:before] = { at: cursor[:at], id: cursor[:source] == 'group' ? cursor[:id] : nil } if cursor
      request[:order] = 'LONGEST_WAIT' if longest_wait? && matching
      page = ordered_groups(group_workspace, request)
      closed_view? ? page.merge('items' => []) : page
    end

    # A control API from before this order refuses it. Then the whole list, with its cases, keeps the last-message order.
    def ordered_groups(group_workspace, request)
      group_workspace.conversations(request)
    rescue Client::PermanentRequestFailed => e
      raise unless e.http_status == 400 && request.key?(:order) && cursor.nil?
      @wait_order_unknown = true
      group_workspace.conversations(request.except(:order))
    end

    # A group chat is "mine" also while I own one of its open cases.
    def owned_group_references
      state(readable, closed: false).where(owner_id: @actor.id).where(WHATSAPP).where.not(DIRECT)
        .where("COALESCE(tickets.wasalx_group_id, '') <> ''").distinct.limit(200)
        .pluck(:wasalx_connection_id, :wasalx_group_id)
        .select { |connection, _group| PortalDelegation::UUID.match?(connection) }
        .map { |connection, group| { connection_id: connection, external_group_id: group } }
    end

    # The database enforces the deadline, so a very large workspace cannot hold a worker.
    def bounded(&block)
      within_deadline('Conversation list timed out', &block)
    end

    # Same read scope as LIST.
    def readable
      TicketPolicy::ReadScope.new(@actor).resolve.where(group_id: @actor.group_ids_access('read'))
    end

    def state(scope, closed:)
      types = Ticket::StateType.where(name: closed ? ['closed'] : OPEN_TYPES).select(:id)
      scope.where(state_id: Ticket::State.where(state_type_id: types).select(:id))
    end

    def filtered(closed:)
      scope = state(readable, closed: closed).joins(last_message_sql)
      # A case of a visible group chat is reached through that chat. Search still finds the case itself.
      scope = scope.where("NOT (#{WHATSAPP} AND NOT #{DIRECT} AND #{GROUP_REFERENCE} IN (?))", @covered) if @covered.any? && query.nil?
      case @input['kind']
      when 'private' then scope = scope.where(WHATSAPP).where(DIRECT)
      when 'email' then scope = native_email(scope)
      end
      scope = by_channel(scope, @input['channel']) if @input['channel']
      scope = scope.where(owner_id: [nil, 1]) if @input['unassigned'] == true
      scope = scope.where(group_id: @input['team_id'].to_i) if @input['team_id']
      scope = scope.where(wasalx_connection_id: @input['connection_id'].downcase) if @input['connection_id']
      scope = scope.where(id: Tag.where(tag_object_id: tag_object_id, tag_item_id: Tag::Item.where(name_downcase: tag.downcase).select(:id)).select(:o_id)) if tag
      query ? search(scope) : scope
    end

    def native_email(scope)
      scope.where("NOT (#{WHATSAPP})").where("NOT (#{GENERIC_CHANNEL_SQL})").where("(#{first_type_sql}) = ?", article_type_id('email'))
    end

    # Explicit handoff keys coexist with native email and pre-handoff WhatsApp cases.
    # Both alternatives keep the same actor, group and kind restrictions.
    def by_channel(scope, channel)
      explicit = scope.where("#{CHANNEL_SQL} = ?", channel)
      case channel
      when WHATSAPP_CHANNEL then explicit.or(scope.where(WHATSAPP))
      when EMAIL_CHANNEL then explicit.or(native_email(scope))
      else explicit
      end
    end

    def search(scope)
      scope.where('tickets.title ILIKE :q OR tickets.number ILIKE :q OR tickets.customer_id IN (:customers)', q: pattern, customers: matching_customers.select(:id))
    end

    def pattern
      "%#{ActiveRecord::Base.sanitize_sql_like(query)}%"
    end

    def matching_customers
      User.where("concat_ws(' ', users.firstname, users.lastname) ILIKE :q OR users.email ILIKE :q OR users.mobile ILIKE :q OR users.phone ILIKE :q", q: pattern)
    end

    def view(scope, name)
      case name
      when 'waiting' then scope.where('last_message.sender_id = ?', sender_id('Customer'))
      when 'mine' then scope.where(owner_id: @actor.id)
      else scope
      end
    end

    def ticket_page
      return [] if closed_view? && @input['view'] == 'waiting'
      scope = view(filtered(closed: closed_view?), @input['view'])
      scope = scope.joins(first_unanswered_sql) if longest_wait?
      key, after, direction = longest_wait? ? [WAITING_SINCE, '>', 'ASC'] : [LAST_AT, '<', 'DESC']
      if cursor
        at = cursor[:at].delete_suffix('Z')
        scope = if cursor[:source] == 'ticket'
                  scope.where("(#{key}, tickets.id) #{after} (?::timestamp, ?)", at, cursor[:id].to_i)
                else
                  scope.where("#{key} #{after} ?::timestamp", at)
                end
      end
      limit_next_query!
      scope.order(Arel.sql("#{key} #{direction}, tickets.id #{direction}")).limit(limit + 1)
        .pluck(Arel.sql('tickets.id'), Arel.sql("to_char(#{key}, 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"')"))
    end

    # Open conversations that match the filters, whichever view or page is selected.
    def ticket_counts_page
      scope = filtered(closed: false)
      %w[waiting mine all].to_h do |name|
        limit_next_query!
        [name, view(scope, name).limit(COUNT_LIMIT).count]
      end
    end

    # Internal notes and system notices are not messages of the conversation.
    def last_message_sql
      <<~SQL.squish
        LEFT JOIN LATERAL (SELECT article.id, article.created_at, article.sender_id FROM ticket_articles article
          WHERE article.ticket_id = tickets.id AND NOT article.internal
            AND article.sender_id IN (#{sender_id('Customer')}, #{sender_id('Agent')})
          ORDER BY article.id DESC LIMIT 1) last_message ON true
      SQL
    end

    # The same start of the wait as `waiting`. Only tickets that wait reach it, and both reads
    # stop at the last staff message, so a long history costs nothing.
    def first_unanswered_sql
      <<~SQL.squish
        JOIN LATERAL (SELECT MIN(article.created_at) AS created_at FROM ticket_articles article
          WHERE article.ticket_id = tickets.id AND NOT article.internal AND article.sender_id = #{sender_id('Customer')}
            AND article.id <= last_message.id
            AND article.id > COALESCE((SELECT answer.id FROM ticket_articles answer
              WHERE answer.ticket_id = tickets.id AND NOT answer.internal AND answer.sender_id = #{sender_id('Agent')}
              ORDER BY answer.id DESC LIMIT 1), 0)) first_unanswered ON true
      SQL
    end

    def first_type_sql
      'SELECT article.type_id FROM ticket_articles article WHERE article.ticket_id = tickets.id AND NOT article.internal ORDER BY article.id LIMIT 1'
    end

    def sender_id(name)
      (@sender_ids ||= {})[name] ||= Integer(Ticket::Article::Sender.find_by!(name: name).id)
    end

    def article_type_id(name)
      Ticket::Article::Type.find_by!(name: name).id
    end

    def tag_object_id
      Tag::Object.find_by(name: 'Ticket')&.id
    end

    def describe_tickets(ids)
      return {} if ids.empty?
      last = last_messages(ids)
      waits = waiting(ids)
      labels = tags(ids)
      emails = email_ids(ids)
      Ticket.where(id: ids).includes(:group, :owner, :customer, state: :state_type).to_h do |ticket|
        [ticket.id.to_s, ticket_item(ticket, last[ticket.id], waits[ticket.id], labels.fetch(ticket.id, []), emails.include?(ticket.id))]
      end
    end

    def ticket_item(ticket, last, wait, labels, email)
      channel = ticket_channel(ticket)
      whatsapp = whatsapp_ticket?(ticket)
      generic = channel.present?
      direct = whatsapp && (ticket.wasalx_bot_conversation.to_s == 'true' || ticket.wasalx_bot_state.present?)
      closed = closed?(ticket)
      owned = ticket.owner_id.present? && ticket.owner_id != 1
      failed = whatsapp || generic ? ticket.wasalx_delivery_status.to_s == 'FAILED_TERMINAL' : last&.fetch(:failed) == true
      kind = if whatsapp
               direct ? 'private' : 'other'
             elsif generic
               'other'
             else
               email ? 'email' : 'other'
             end
      channel ||= WHATSAPP_CHANNEL if whatsapp
      channel ||= EMAIL_CHANNEL if kind == 'email'
      item = { kind: kind,
        id: ticket.id.to_s, ticket_number: ticket.number, title: ticket.title, name: ticket.customer&.fullname.presence || ticket.title,
        preview: last&.fetch(:preview), last_sender: last&.fetch(:sender),
        last_at: (last ? last[:at] : ticket.created_at).utc.iso8601(6),
        waiting_since: closed ? nil : wait&.fetch(:since), unread: closed ? 0 : wait&.fetch(:count) || 0,
        state: ticket.state.name, closed: closed, team: ticket.group.name, team_id: ticket.group_id.to_s,
        owner: owned ? ticket.owner&.fullname : nil, owner_id: owned ? ticket.owner_id.to_s : nil, mine: ticket.owner_id == @actor.id,
        bot: !closed && whatsapp && bot?(ticket), tags: labels,
        connection_id: whatsapp ? ticket.wasalx_connection_id.presence : nil,
        connection_name: whatsapp ? @connections[ticket.wasalx_connection_id.to_s] : nil,
        delivery_failed: failed }
      item[:channel] = channel if channel && CHANNEL_KEY.match?(channel)
      item
    end

    def group_item(group, teams)
      preview = preview_text(group['preview'])
      preview = preview_text("#{group['author']}: #{preview}") if preview && group['author'].present?
      { kind: 'group', channel: WHATSAPP_CHANNEL, id: group.fetch('id'), ticket_number: nil, title: group.fetch('name'), name: group.fetch('name'),
        preview: preview, last_sender: group['last_sender'], last_at: group.fetch('last_at'),
        waiting_since: group['waiting_since'], unread: group.fetch('unread_count'), state: nil, closed: false,
        team: teams[group['team_id']], team_id: teams.key?(group['team_id']) ? group['team_id'] : nil, owner: nil, owner_id: nil,
        mine: group.fetch('mine'), bot: false, tags: group_tags(group['tags']), connection_id: group.fetch('connection_id'),
        connection_name: group.fetch('connection_name'), delivery_failed: group.fetch('delivery_failed') }
    end

    # Older control APIs send no group tags.
    def group_tags(value)
      Array(value).select { |tag| tag.is_a?(String) && tag.length.between?(1, 250) }.first(50)
    end

    # The control API returns only teams that the actor can read.
    def team_names(ids)
      ids.empty? ? {} : Group.where(id: ids.uniq).pluck(:id, :name).to_h { |id, name| [id.to_s, name] }
    end

    def last_messages(ids)
      latest = Ticket::Article.where(ticket_id: ids, internal: false, sender_id: [sender_id('Customer'), sender_id('Agent')])
        .group(:ticket_id).select('MAX(ticket_articles.id)')
      # Enough of the body for a preview; an email can hold megabytes.
      Ticket::Article.where(id: latest).pluck(:ticket_id, :created_at, :sender_id, :content_type, :preferences, Arel.sql('LEFT(ticket_articles.body, 20000)'))
        .to_h do |ticket_id, at, sender, content_type, preferences, body|
          data = preferences.to_h.transform_keys(&:to_s)
          text = content_type == 'text/html' ? CGI.unescapeHTML(ActionController::Base.helpers.strip_tags(body.to_s)) : body
          [ticket_id, { at: at, preview: preview_text(text), failed: data['delivery_status'] == 'fail',
            sender: sender == sender_id('Customer') ? 'customer' : data['wasalx_origin'] == 'bot' ? 'bot' : 'agent' }]
        end
    end

    def preview_text(value)
      text = value.to_s.gsub(/[[:cntrl:][:space:]]+/, ' ').strip
      return nil if text.empty?
      return text if text.length <= PREVIEW_LIMIT
      result = +''
      text[0, PREVIEW_LIMIT * 4].each_grapheme_cluster do |cluster|
        break if result.length + cluster.length > PREVIEW_LIMIT - 1
        result << cluster
      end
      "#{result.rstrip}…"
    end

    # Customer messages after the last staff or bot message.
    def waiting(ids)
      answered = Ticket::Article.where(ticket_id: ids, internal: false, sender_id: sender_id('Agent')).group(:ticket_id).maximum(:id)
      rows = Ticket::Article.where(ticket_id: ids, internal: false, sender_id: sender_id('Customer'))
      unanswered = ids.map { |id| rows.where(ticket_id: id).where('ticket_articles.id > ?', answered.fetch(id, 0)) }.reduce(:or)
      unanswered.group(:ticket_id).pluck(:ticket_id, Arel.sql('MIN(ticket_articles.created_at)'), Arel.sql('COUNT(*)'))
        .to_h { |id, since, count| [id, { since: since.utc.iso8601(6), count: [count, UNREAD_LIMIT].min }] }
    end

    def tags(ids)
      pairs = Tag.where(tag_object_id: tag_object_id, o_id: ids).pluck(:o_id, :tag_item_id)
      names = pairs.empty? ? {} : Tag::Item.where(id: pairs.map(&:last).uniq).pluck(:id, :name).to_h
      pairs.group_by(&:first).transform_values { |rows| rows.filter_map { |_, item| names[item] }.sort }
    end

    # Same rule as the SHOW channel: the first public message decides.
    def email_ids(ids)
      first = Ticket::Article.where(ticket_id: ids, internal: false).group(:ticket_id).select('MIN(ticket_articles.id)')
      Ticket::Article.where(id: first, type_id: article_type_id('email')).pluck(:ticket_id)
    end

    def ticket_channel(ticket)
      return nil unless ticket.respond_to?(:wasalx_channel)

      value = ticket.wasalx_channel.to_s.strip
      value.empty? ? nil : value.upcase(:ascii)
    end

    def whatsapp_ticket?(ticket)
      return false unless ticket.wasalx_connection_id.present?

      channel = ticket_channel(ticket)
      channel.nil? || channel == WHATSAPP_CHANNEL
    end

    def whatsapp_context(ticket)
      return {} unless whatsapp_ticket?(ticket)
      value = Client.get("/internal/v1/zammad/tickets/#{Integer(ticket.id)}/context", scope: 'zammad:context')
      value['connection_id'] == ticket.wasalx_connection_id.to_s ? value : {}
    rescue Client::RequestFailed
      {}
    end
  end
end
