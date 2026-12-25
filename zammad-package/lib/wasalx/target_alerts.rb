# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require_relative 'client'
require_relative 'membership_projection'
require_relative 'portal_reports'
require_relative 'service_identity'

module Wasalx
  # Tells the control API which waiting conversations are close to their native escalation time or past it.
  # It stores, shows and emails the alerts. An alert row is written only after the control API accepted the
  # alert, and the control API ignores one that it already has, so a stopped run repeats nothing.
  module TargetAlerts
    PATH = '/internal/v1/zammad/target-alerts'.freeze
    SCOPE = 'zammad:target-alerts'.freeze
    BATCH = 100
    REQUEST = 20
    MAX_PEOPLE = 500
    RETENTION = 90 * 86_400

    # Native working hours are already part of escalation_at. A miss has no owner condition: the team hears of it.
    DUE = <<~SQL.squeeze(' ').freeze
      SELECT tickets.id FROM tickets #{PortalReports::STATES}
      WHERE #{PortalReports::WAITING} AND tickets.escalation_at > :from AND tickets.escalation_at <= :to
        AND (:unassigned OR tickets.owner_id <> 1)
        AND NOT EXISTS (SELECT 1 FROM wasalx_target_alerts sent
          WHERE sent.ticket_id = tickets.id AND sent.kind = :kind AND sent.escalation_at = tickets.escalation_at)
      ORDER BY tickets.escalation_at, tickets.id LIMIT :limit
    SQL
    # Answered, closed, deleted, with a bot, or given another escalation time.
    ENDED = <<~SQL.squeeze(' ').freeze
      SELECT sent.id FROM wasalx_target_alerts sent
      WHERE sent.active AND NOT EXISTS (SELECT 1 FROM tickets #{PortalReports::STATES}
        WHERE tickets.id = sent.ticket_id AND tickets.escalation_at = sent.escalation_at AND #{PortalReports::WAITING})
      ORDER BY sent.id LIMIT :limit
    SQL

    class << self
      def run(now: Time.now.utc)
        resolve_ended
        settings = WasalxTargetAlertSetting.find_by(name: 'default')
        if settings&.missed_group_id
          team = User.group_access(settings.missed_group_id, 'read').to_a.uniq
          alert('MISSED', from: settings.missed_since, to: now) { team }
        end
        if settings&.warn_minutes
          alert('DUE_SOON', from: now, to: now + settings.warn_minutes * 60, unassigned: false) do |ticket|
            User.where(id: ticket.owner_id).to_a
          end
        end
        WasalxTargetAlert.where(active: false).where('updated_at < ?', now - RETENTION).delete_all
      rescue Client::RequestFailed => e
        # The next run sends what is still due.
        Rails.logger.warn("event=wasalx_target_alerts_deferred error=#{e.class.name} status=#{e.http_status}")
      end

      private

      def ids(sql, **binds)
        ActiveRecord::Base.connection.select_values(
          ActiveRecord::Base.sanitize_sql_array([sql, { limit: BATCH }.merge(binds)])
        ).map(&:to_i)
      end

      def resolve_ended
        WasalxTargetAlert.where(id: ids(ENDED)).to_a.each_slice(REQUEST) do |rows|
          send_alerts(rows.map { |row| reference('RESOLVE', row.kind, row.ticket_id, row.escalation_at) })
          WasalxTargetAlert.where(id: rows.map(&:id)).update_all(active: false, updated_at: Time.now.utc)
        end
      end

      def alert(kind, from:, to:, unassigned: true)
        found = ids(DUE, kind: kind, from: from, to: to, unassigned: unassigned)
        eligible = Hash.new { |cache, user| cache[user] = staff?(user) }
        Ticket.where(id: found).to_a.each_slice(REQUEST) do |tickets|
          due = tickets.filter_map do |ticket|
            # Answered while this ran: the time is gone or now belongs to a later target.
            next unless ticket.escalation_at && ticket.escalation_at > from && ticket.escalation_at <= to

            people = yield(ticket).select { |user| eligible[user] && TicketPolicy.new(user, ticket).agent_read_access? }
            [ticket, people.first(MAX_PEOPLE)]
          end
          told = due.select { |_ticket, people| people.any? }
          send_alerts(told.map do |ticket, people|
            reference('RAISE', kind, ticket.id, ticket.escalation_at)
              .merge(ticket_number: ticket.number.to_s, users: people.map { |user| user.id.to_s })
          end)
          # A conversation that nobody may be told about is settled too, so it cannot hold up the others.
          due.each { |ticket, people| record(kind, ticket, people.any?) }
        end
      end

      def staff?(user)
        row = WasalxMembership.find_by(user_id: user.id)
        !row.nil? && row.member_state == 'ACTIVE' && row.portal_role != 'auditor' &&
          MembershipProjection.native_access_matches?(user, row.portal_role, row.member_state) &&
          !ServiceIdentity.automation?(user)
      end

      def record(kind, ticket, active)
        WasalxTargetAlert.create!(ticket_id: ticket.id, kind: kind, escalation_at: ticket.escalation_at, active: active)
      rescue ActiveRecord::RecordNotUnique
        nil # Another run recorded the same alert.
      end

      def reference(action, kind, ticket_id, escalation_at)
        { action: action, kind: kind, ticket_id: ticket_id.to_s, due_at: escalation_at.utc.iso8601(3) }
      end

      def send_alerts(alerts)
        Client.post(PATH, { alerts: alerts }, scope: SCOPE) if alerts.any?
      end
    end
  end
end
