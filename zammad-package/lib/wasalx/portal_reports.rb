# SPDX-License-Identifier: AGPL-3.0-only
require 'date'
# Copyright (c) 2026 WasalX
require 'time'
require_relative 'query_deadline'

module Wasalx
  # Read-only aggregates over native tickets in the teams that the actor may read.
  class PortalReports
    include QueryDeadline
    ROLES = %w[tenant_owner tenant_admin supervisor].freeze
    MAXIMUM_DAYS = 92
    MAXIMUM_AGENTS = 200
    MAXIMUM_PEOPLE = 20
    MAXIMUM_TAGS = 5

    # A native update keeps the first unanswered customer message in last_contact_customer_at.
    WAITING = <<~SQL.squeeze(' ').freeze
      state_type.name NOT IN ('closed', 'merged', 'removed') AND tickets.last_contact_customer_at IS NOT NULL
      AND (tickets.last_contact_agent_at IS NULL OR tickets.last_contact_agent_at < tickets.last_contact_customer_at)
      AND COALESCE(tickets.wasalx_bot_state, '') NOT IN ('BOT', 'ACTION_PENDING')
    SQL
    STATES = <<~SQL.freeze
      JOIN ticket_states state ON state.id = tickets.state_id
      JOIN ticket_state_types state_type ON state_type.id = state.state_type_id
    SQL
    # Bot messages are notes, so the communication flag already leaves them out,
    # exactly as in the native first_response_at. The rating question is not an answer.
    MESSAGES = <<~SQL.freeze
      FROM ticket_articles article
      JOIN tickets ON tickets.id = article.ticket_id
      JOIN ticket_article_senders sender ON sender.id = article.sender_id
      JOIN ticket_article_types type ON type.id = article.type_id
      WHERE tickets.group_id IN (:group_ids) AND article.internal = FALSE AND type.communication = TRUE
        AND sender.name IN ('Customer', 'Agent')
        AND NOT EXISTS (SELECT 1 FROM wasalx_rating_requests rating WHERE rating.article_id = article.id)
    SQL
    PERIOD = <<~SQL.squeeze(' ').strip.freeze
      BETWEEN TIMEZONE('UTC', TIMEZONE(:zone, CAST(:from_day AS timestamp)))
      AND TIMEZONE('UTC', TIMEZONE(:zone, CAST(:to_day AS timestamp) + INTERVAL '1 day')) - INTERVAL '1 microsecond'
    SQL

    WAITING_TEAMS = <<~SQL.freeze
      SELECT tickets.group_id AS team_id, COUNT(*) AS open, COUNT(*) FILTER (WHERE #{WAITING}) AS waiting,
        COUNT(*) FILTER (WHERE tickets.owner_id = 1) AS unassigned,
        MIN(tickets.last_contact_customer_at) FILTER (WHERE #{WAITING}) AS longest
      FROM tickets #{STATES}
      WHERE tickets.group_id IN (:group_ids) AND state_type.name NOT IN ('closed', 'merged', 'removed')
      GROUP BY tickets.group_id
    SQL
    WAITING_LONGEST = <<~SQL.freeze
      SELECT tickets.id FROM tickets #{STATES}
      WHERE tickets.group_id IN (:group_ids) AND #{WAITING}
      ORDER BY tickets.last_contact_customer_at, tickets.id LIMIT 10
    SQL
    ANSWERED_TODAY = <<~SQL.freeze
      SELECT COUNT(DISTINCT article.ticket_id) AS answered #{MESSAGES}
        AND sender.name = 'Agent' AND article.created_at #{PERIOD}
    SQL

    # The people who can own a conversation of these teams, those with the most open ones first.
    PEOPLE = <<~SQL.freeze
      WITH staff AS (
        SELECT direct.user_id FROM groups_users direct WHERE direct.group_id IN (:group_ids) AND direct.access = 'full'
        UNION
        SELECT holder.user_id FROM roles_groups shared
        JOIN roles role ON role.id = shared.role_id AND role.active
        JOIN roles_users holder ON holder.role_id = role.id
        WHERE shared.group_id IN (:group_ids) AND shared.access = 'full'
      ), owned AS (
        SELECT tickets.owner_id, COUNT(*) AS open FROM tickets #{STATES}
        WHERE tickets.group_id IN (:group_ids) AND state_type.name NOT IN ('closed', 'merged', 'removed')
        GROUP BY tickets.owner_id
      )
      SELECT person.id AS user_id, COALESCE(owned.open, 0) AS open, COUNT(*) OVER () AS total
      FROM staff JOIN users person ON person.id = staff.user_id AND person.active
      LEFT JOIN owned ON owned.owner_id = person.id
      WHERE person.id NOT IN (:machine_ids)
      ORDER BY COALESCE(owned.open, 0) DESC, person.firstname, person.lastname, person.id LIMIT #{MAXIMUM_PEOPLE}
    SQL

    # One reply time for each conversation: its first customer message in the period
    # to the first answer after it. The native columns describe only the first case
    # of a WhatsApp chat, which keeps one ticket through many cases.
    MESSAGE_ROWS = <<~SQL.freeze
      WITH messages AS MATERIALIZED (
        SELECT article.ticket_id, tickets.group_id, article.created_at, sender.name = 'Customer' AS incoming,
          CAST((article.created_at AT TIME ZONE 'UTC') AT TIME ZONE :zone AS date) AS day
        #{MESSAGES} AND article.created_at #{PERIOD}
      )
    SQL
    CONVERSATIONS = <<~SQL.freeze
      #{MESSAGE_ROWS}, first_message AS (
        SELECT ticket_id, group_id, MIN(created_at) AS received FROM messages WHERE incoming GROUP BY ticket_id, group_id
      ), replies AS (
        SELECT first_message.ticket_id, first_message.group_id, first_message.received, MIN(messages.created_at) AS replied
        FROM first_message LEFT JOIN messages ON messages.ticket_id = first_message.ticket_id
          AND NOT messages.incoming AND messages.created_at >= first_message.received
        GROUP BY first_message.ticket_id, first_message.group_id, first_message.received
      )
      SELECT group_id AS team_id, COUNT(*) AS conversations, COUNT(replied) AS answered,
        PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY EXTRACT(EPOCH FROM replied - received)) AS first_reply
      FROM replies GROUP BY GROUPING SETS ((), (group_id))
    SQL
    CONVERSATION_DAYS = <<~SQL.freeze
      #{MESSAGE_ROWS}, first_message AS (
        SELECT ticket_id, day, MIN(created_at) AS received FROM messages WHERE incoming GROUP BY ticket_id, day
      )
      SELECT CAST(first_message.day AS text) AS day, COUNT(DISTINCT first_message.ticket_id) AS received,
        COUNT(DISTINCT messages.ticket_id) AS answered
      FROM first_message LEFT JOIN messages ON messages.ticket_id = first_message.ticket_id
        AND messages.day = first_message.day AND NOT messages.incoming AND messages.created_at >= first_message.received
      GROUP BY first_message.day
    SQL
    CLOSED_ROWS = <<~SQL.freeze
      FROM tickets #{STATES}
      WHERE tickets.group_id IN (:group_ids) AND state_type.name = 'closed' AND tickets.last_close_at #{PERIOD}
    SQL
    CLOSED_TEAMS = "SELECT tickets.group_id AS team_id, COUNT(*) AS closed #{CLOSED_ROWS} GROUP BY tickets.group_id".freeze
    CLOSED_DAYS = <<~SQL.freeze
      SELECT CAST(CAST((tickets.last_close_at AT TIME ZONE 'UTC') AT TIME ZONE :zone AS date) AS text) AS day, COUNT(*) AS closed
      #{CLOSED_ROWS} GROUP BY 1
    SQL
    CLOSED_AGENTS = <<~SQL.freeze
      SELECT tickets.owner_id AS user_id, COUNT(*) AS closed #{CLOSED_ROWS}
        AND tickets.owner_id NOT IN (:machine_ids) GROUP BY tickets.owner_id
    SQL
    # close_at is the first close, so it is correct against created_at only for that first case.
    CLOSE_TIME = <<~SQL.freeze
      SELECT PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY EXTRACT(EPOCH FROM tickets.close_at - tickets.created_at)) AS close
      FROM tickets #{STATES}
      WHERE tickets.group_id IN (:group_ids) AND state_type.name NOT IN ('merged', 'removed') AND tickets.close_at #{PERIOD}
    SQL
    # Zammad compares the first answer with the reply target in working minutes and keeps the
    # difference; it stays empty where no target applied. Like close_at it knows only the first
    # case, so later cases of a WhatsApp chat are not counted at all instead of being guessed.
    FIRST_REPLY_TARGETS = <<~SQL.freeze
      SELECT COUNT(*) AS replies, COUNT(*) FILTER (WHERE tickets.first_response_diff_in_min >= 0) AS within
      FROM tickets #{STATES}
      WHERE tickets.group_id IN (:group_ids) AND state_type.name NOT IN ('merged', 'removed')
        AND tickets.first_response_diff_in_min IS NOT NULL AND tickets.first_response_at #{PERIOD}
    SQL
    # The tags that the conversations with a customer message in the period carry now.
    TOP_TAGS = <<~SQL.freeze
      SELECT item.name, COUNT(*) AS conversations
      FROM (SELECT DISTINCT article.ticket_id #{MESSAGES} AND sender.name = 'Customer' AND article.created_at #{PERIOD}) received
      JOIN tags ON tags.o_id = received.ticket_id
      JOIN tag_objects object ON object.id = tags.tag_object_id AND object.name = 'Ticket'
      JOIN tag_items item ON item.id = tags.tag_item_id
      GROUP BY item.id, item.name ORDER BY COUNT(*) DESC, item.name LIMIT #{MAXIMUM_TAGS}
    SQL
    # Imported phone replies and bot output carry an origin and have no agent.
    AGENT_REPLIES = <<~SQL.freeze
      SELECT article.created_by_id AS user_id, COUNT(*) AS replies #{MESSAGES}
        AND sender.name = 'Agent' AND article.created_by_id NOT IN (:machine_ids) AND article.created_at #{PERIOD}
        AND COALESCE(article.preferences, '') NOT LIKE '%wasalx_origin:%'
      GROUP BY article.created_by_id
    SQL
    RATINGS = <<~SQL.freeze
      SELECT GROUPING(owner_id) AS total, owner_id AS user_id, AVG(score) AS average, COUNT(*) AS answers
      FROM wasalx_rating_requests
      WHERE group_id IN (:group_ids) AND state = 'ANSWERED' AND answered_at #{PERIOD}
      GROUP BY GROUPING SETS ((), (owner_id))
    SQL

    def initialize(actor:, envelope:, authorizer:)
      @actor = actor
      @envelope = envelope
      @input = envelope.fetch('input')
      @authorizer = authorizer
    end

    def call
      # The control API stops waiting after 12 seconds.
      result = within_deadline('Report took too long') do
        case @envelope.fetch('operation')
        when 'WAITING_SUMMARY' then waiting
        when 'REPORT_SUMMARY' then report
        else raise ArgumentError
        end
      end
      # Access can change while the numbers are read.
      fresh = @authorizer.call
      raise Exceptions::Forbidden unless fresh && fresh.id == @actor.id

      result
    end

    private

    def rows(sql, **binds)
      limit_next_query!
      ActiveRecord::Base.connection.select_all(
        ActiveRecord::Base.sanitize_sql_array([sql, { group_ids: @groups.map(&:id), zone: zone }.merge(binds)])
      ).to_a
    end

    def zone
      @zone ||= begin
        name = Setting.get('timezone_default').to_s
        ActiveSupport::TimeZone[name] ? name : 'UTC'
      end
    end

    def readable_groups
      Group.where(id: @actor.group_ids_access('read')).order(:name, :id).to_a
    end

    def waiting
      raise ArgumentError unless @input == {}

      @groups = readable_groups.select(&:active)
      today = Time.now.in_time_zone(zone).to_date.iso8601
      by_team = rows(WAITING_TEAMS).to_h { |row| [row['team_id'].to_i, row] }
      teams = @groups.map do |group|
        row = by_team.fetch(group.id, {})
        { id: group.id.to_s, name: group.name, waiting: row['waiting'].to_i, open: row['open'].to_i,
          unassigned: row['unassigned'].to_i, longest_wait_since: instant(row['longest']) }
      end
      { teams: teams, longest: longest,
        totals: %i[waiting open unassigned].to_h { |key| [key, teams.sum { |team| team[key] }] }
                                           .merge(answered_today: rows(ANSWERED_TODAY, from_day: today, to_day: today)
                                             .first['answered'].to_i),
        **(reader? ? people : {}) }
    end

    # Only for those who oversee others.
    def people
      staff = rows(PEOPLE, machine_ids: machine_ids)
      users = User.where(id: staff.map { |row| row['user_id'].to_i }).to_a
      known = PortalAvailability.owners(users).to_h { |person| [person[:id], person] }
      { people: staff.filter_map { |row| known[row['user_id'].to_s]&.merge(open: row['open'].to_i) },
        people_total: staff.first ? staff.first['total'].to_i : 0 }
    end

    def longest
      ids = rows(WAITING_LONGEST).map { |row| row['id'].to_i }
      tickets = Ticket.where(id: ids).includes(:group, :owner, :customer).index_by(&:id)
      ids.filter_map do |id|
        ticket = tickets[id]
        next unless ticket

        kind = kind(ticket)
        { id: ticket.id.to_s, kind: kind, ticket_number: ticket.number.to_s,
          name: (ticket.wasalx_group_name.presence if kind == 'group') || ticket.customer&.fullname || ticket.title,
          waiting_since: instant(ticket.last_contact_customer_at), team: ticket.group&.name,
          owner: ticket.owner_id == 1 ? nil : ticket.owner&.fullname }
      end
    end

    def kind(ticket)
      if ticket.wasalx_connection_id.present?
        direct = ticket.wasalx_bot_conversation.to_s == 'true' || ticket.wasalx_bot_state.present?
        return direct ? 'private' : 'group'
      end
      type = ticket.create_article_type_id && Ticket::Article::Type.lookup(id: ticket.create_article_type_id)
      type&.name == 'email' ? 'email' : 'other'
    end

    def reader?
      membership = WasalxMembership.find_by(portal_user_id: @envelope.fetch('actor').fetch('user_id'))
      membership && ROLES.include?(membership.portal_role)
    end

    def report
      raise Exceptions::Forbidden unless reader?
      raise ArgumentError unless (@input.keys - %w[from to team_id]).empty?

      from = date!('from')
      to = date!('to')
      raise ArgumentError unless from <= to && (to - from).to_i < MAXIMUM_DAYS

      @groups = readable_groups
      if @input['team_id']
        raise ArgumentError unless @input['team_id'].is_a?(String) && @input['team_id'].match?(/\A[1-9][0-9]{0,15}\z/)

        @groups = @groups.select { |group| group.id.to_s == @input['team_id'] }
        raise Exceptions::Forbidden if @groups.empty?
      end
      summary(from, to, from_day: from.iso8601, to_day: to.iso8601)
    end

    def date!(key)
      value = @input[key]
      raise ArgumentError unless value.is_a?(String) && value.match?(/\A20[0-9]{2}-[0-9]{2}-[0-9]{2}\z/)

      Date.iso8601(value)
    end

    def summary(from, to, **period)
      machines = { machine_ids: machine_ids }
      conversations = rows(CONVERSATIONS, **period).to_h { |row| [row['team_id']&.to_i, row] }
      closed = rows(CLOSED_TEAMS, **period).to_h { |row| [row['team_id'].to_i, row['closed'].to_i] }
      ratings = rows(RATINGS, **period)
      rating = ratings.find { |row| row['total'].to_i == 1 } || {}
      total = conversations.fetch(nil, {})
      targets = rows(FIRST_REPLY_TARGETS, **period).first || {}
      { timezone: zone,
        totals: { conversations: total['conversations'].to_i, answered: total['answered'].to_i, closed: closed.values.sum,
                  first_reply_median_seconds: seconds(total['first_reply']),
                  first_replies_with_target: targets['replies'].to_i, first_replies_within_target: targets['within'].to_i,
                  close_median_seconds: seconds(rows(CLOSE_TIME, **period).first['close']),
                  rating_average: average(rating['average']), rating_count: rating['answers'].to_i },
        by_day: days(from, to, period),
        by_team: @groups.filter_map do |group|
          row = conversations.fetch(group.id, {})
          next unless group.active || row.any? || closed.key?(group.id)

          { id: group.id.to_s, name: group.name, conversations: row['conversations'].to_i,
            first_reply_median_seconds: seconds(row['first_reply']), closed: closed.fetch(group.id, 0) }
        end,
        by_agent: agents(ratings, rows(AGENT_REPLIES, **machines, **period), rows(CLOSED_AGENTS, **machines, **period),
                         machines[:machine_ids]),
        top_tags: rows(TOP_TAGS, **period).map { |row| { name: row['name'], conversations: row['conversations'].to_i } } }
    end

    def days(from, to, period)
      messages = rows(CONVERSATION_DAYS, **period).to_h { |row| [row['day'], row] }
      closed = rows(CLOSED_DAYS, **period).to_h { |row| [row['day'], row['closed'].to_i] }
      (from..to).map(&:iso8601).map do |day|
        row = messages.fetch(day, {})
        { date: day, received: row['received'].to_i, answered: row['answered'].to_i, closed: closed.fetch(day, 0) }
      end
    end

    def agents(ratings, replies, closed, machines)
      replies = replies.to_h { |row| [row['user_id'].to_i, row['replies'].to_i] }
      closed = closed.to_h { |row| [row['user_id'].to_i, row['closed'].to_i] }
      averages = ratings.select { |row| row['total'].to_i.zero? && row['user_id'] }
                        .to_h { |row| [row['user_id'].to_i, average(row['average'])] }
      ids = (replies.keys | closed.keys | averages.keys) - machines
      ids = ids.sort_by { |id| [-replies.fetch(id, 0), -closed.fetch(id, 0), id] }.first(MAXIMUM_AGENTS)
      names = User.where(id: ids).to_h { |user| [user.id, user.fullname] }
      ids.filter_map do |id|
        next unless names[id]

        { id: id.to_s, name: names[id], replies: replies.fetch(id, 0), closed: closed.fetch(id, 0),
          rating_average: averages[id] }
      end
    end

    # The system account, the tenant service identity and anything holding a machine permission.
    def machine_ids
      machine = User.where('login LIKE ?', "#{ServiceIdentity::LOGIN_PREFIX}%").pluck(:id) +
                User.joins(roles: :permissions).where(permissions: { name: %w[wasalx_service wasalx_privacy] }).distinct.pluck(:id)
      ([1] + machine).uniq
    end

    def seconds(value)
      value&.to_f&.round
    end

    def average(value)
      value&.to_f&.round(2)
    end

    def instant(value)
      return if value.nil?

      # select_all may return a plain UTC string for an untyped aggregate.
      value = Time.iso8601("#{value.tr(' ', 'T')}Z") if value.is_a?(String)
      value.utc.iso8601(3)
    end
  end
end
