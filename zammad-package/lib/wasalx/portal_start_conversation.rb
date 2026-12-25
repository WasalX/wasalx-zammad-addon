# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require 'digest'
require 'json'
require 'time'
require_relative 'portal_team_administration'

module Wasalx
  # Starts a WhatsApp conversation from an official number, and sends an approved
  # template in a case whose customer window is closed. The platform owns every
  # admission rule and the only provider send. The operation row is committed
  # before that send, so a repeated request reads the outcome and never sends again.
  class PortalStartConversation
    class Conflict < PortalTeamAdministration::Conflict; end

    API = '/internal/v1/zammad/'.freeze
    START = 'CONVERSATION_START'.freeze
    TEMPLATE = 'TICKET_TEMPLATE_SEND'.freeze
    # The service token of one request expires after two minutes. After this time a
    # send that the platform does not know can no longer arrive.
    SETTLED_AFTER = 180
    REASONS = {
      'CONVERSATION_START_NUMBER_UNAVAILABLE' => 'NUMBER_UNAVAILABLE',
      'CONVERSATION_START_CONTACT_UNAVAILABLE' => 'CONTACT_UNAVAILABLE',
      'CONVERSATION_START_TEMPLATE_CHANGED' => 'TEMPLATE_CHANGED',
      'CONVERSATION_START_CONVERSATION_EXISTS' => 'CONVERSATION_EXISTS',
      'META_TICKET_TEMPLATE_PAYMENT_RESPONSIBILITY_REQUIRED' => 'PAYMENT_RESPONSIBILITY_REQUIRED',
      'META_TICKET_TEMPLATE_ACCOUNT_RETIRED' => 'ACCOUNT_RETIRED'
    }.freeze

    def initialize(actor:, envelope:)
      @actor = actor
      @envelope = envelope
      @input = envelope.fetch('input')
    end

    def call
      case @envelope.fetch('operation')
      when 'CONVERSATION_START_OPTIONS' then options
      when START then start
      when 'CONVERSATION_START_RECEIPT' then receipt(START)
      when 'TICKET_TEMPLATE_LIST' then templates
      when TEMPLATE then send_template
      when 'TICKET_TEMPLATE_RECEIPT' then receipt(TEMPLATE)
      else raise ArgumentError
      end
    end

    private

    def options
      keys!(%w[connection_id query])
      payload = { query: text!(@input.fetch('query', ''), 160, blank: true) }
      payload[:connection_id] = uuid!(@input['connection_id']) if @input.key?('connection_id')
      result = remote('conversation-starts/options', payload)
      { connections: result.fetch('connections').map { |row| row.slice('id', 'name', 'phone', 'templates') },
        connection_id: result['connection_id'], templates_state: result.fetch('templates_state'),
        templates: result.fetch('templates').map { |row| present_template(row) },
        teams: teams.map { |group| { id: group.id.to_s, name: group.name } } }
    end

    def templates
      keys!(%w[ticket_id])
      ticket = whatsapp_ticket!
      return { window: 'UNKNOWN', templates: [] } unless ticket.wasalx_bot_state == 'HUMAN' && writable?(ticket)

      result = remote('ticket-templates/catalog', target(ticket))
      { window: result.fetch('window'), templates: result.fetch('templates').map { |row| present_template(row) } }
    rescue Client::RequestFailed => e
      raise unless [404, 409].include?(e.http_status)

      { window: 'UNKNOWN', templates: [] }
    end

    def start
      keys!(%w[operation_id connection_id to customer_name template_id variables team_id])
      operation = uuid!(@input['operation_id'])
      connection = uuid!(@input['connection_id'])
      phone = phone!(@input['to'])
      name = text!(@input.fetch('customer_name', ''), 100, blank: true)
      selection = selection!
      team_id = id!(@input['team_id'])
      row = find_operation(operation, START)
      return resume(row) if row

      team = teams.find { |group| group.id == team_id }
      raise Exceptions::Forbidden unless team && TicketPolicy.new(@actor, Ticket.new(group_id: team.id)).create?

      begin
        plan = remote('conversation-starts/prepare', { connection_id: connection, phone: phone }.merge(selection))
      rescue Client::RequestFailed => e
        # The preparation only reads, so nothing was created or sent.
        return refuse_unadmitted(operation, 'CANCELLED_CREATE_TICKET', nil, reason(e))
      end
      return existing_case(operation, plan.fetch('ticket_id')) if plan['state'] == 'EXISTING'

      row = Transaction.execute { admit_start(operation, plan, selection, team, name, phone) }
      return row if row.is_a?(Hash)

      ticket = Ticket.find(row.ticket_id)
      deliver(row, 'conversation-starts/send', target(ticket).merge(selection)
        .merge(ticket_number: ticket.number.to_s, customer_id: ticket.customer_id))
    end

    def send_template
      keys!(%w[operation_id ticket_id template_id variables])
      operation = uuid!(@input['operation_id'])
      selection = selection!
      ticket = whatsapp_ticket!(write: true)
      row = find_operation(operation, TEMPLATE, ticket)
      return resume(row) if row

      begin
        catalog = ticket.wasalx_bot_state == 'HUMAN' ? remote('ticket-templates/catalog', target(ticket)) : {}
      rescue Client::RequestFailed => e
        return refuse_unadmitted(operation, 'CANCELLED', ticket, reason(e))
      end
      return refuse_unadmitted(operation, 'CANCELLED', ticket, 'WINDOW_NOT_CLOSED') unless catalog['window'] == 'CLOSED'

      template = catalog.fetch('templates').find do |item|
        item['id'] == selection[:template_id] && item['semanticSha256'] == selection[:template_sha256] &&
          item['parameterCount'] == selection[:parameters].length
      end
      return refuse_unadmitted(operation, 'CANCELLED', ticket, 'TEMPLATE_CHANGED') unless template

      row = Transaction.execute do
        lock!(operation)
        raise Conflict if WasalxTicketOperation.exists?(operation_id: operation)

        ticket.lock!
        whatsapp_ticket!(write: true)
        pending!(operation, TEMPLATE, ticket, template_article(ticket, template, selection, operation), created: false)
      end
      deliver(row, 'ticket-templates/send', target(ticket).merge(selection))
    end

    def receipt(kind)
      keys!(%w[operation_id action] + (kind == TEMPLATE ? ['ticket_id'] : []))
      action = @input.fetch('action', 'LOOKUP')
      raise ArgumentError unless %w[LOOKUP CANCEL_IF_UNADMITTED].include?(action)

      operation = uuid!(@input['operation_id'])
      ticket = kind == TEMPLATE ? whatsapp_ticket! : nil
      row = find_operation(operation, kind, ticket, request: false)
      return resume(row) if row
      return { state: 'UNKNOWN' } if action == 'LOOKUP'

      # A terminal tombstone fences a delayed original request.
      refuse_unadmitted(operation, ticket ? 'CANCELLED' : 'CANCELLED_CREATE_TICKET', ticket, 'CANCELLED')
    end

    # The caller holds the transaction. Returns the pending operation, or a final answer.
    def admit_start(operation, plan, selection, team, name, phone)
      lock!(operation)
      raise Conflict if WasalxTicketOperation.exists?(operation_id: operation)

      key = plan.fetch('correlation_key')
      lock!("wasalx:conversation-start:#{key}")
      ticket = plan['ticket_id'] && Ticket.find_by(id: plan['ticket_id'])
      ticket ||= Ticket.where(wasalx_correlation_key: key).order(id: :desc).first
      if ticket
        ticket.lock!
        return existing_case(operation, ticket.id) if starting?(ticket)
        return record_refusal(operation, 'CANCELLED_CREATE_TICKET', nil, 'CONVERSATION_EXISTS') unless writable?(ticket)
      end
      created = ticket.nil?
      ticket ||= create_ticket(plan, team, customer!(plan.fetch('customer_login'), name, phone))
      pending!(operation, START, ticket, template_article(ticket, plan.fetch('template'), selection, operation), created: created)
    end

    def create_ticket(plan, team, customer)
      state = Ticket::State.where(state_type_id: Ticket::StateType.where(name: 'open').select(:id), active: true).order(:id).first!
      title = "#{customer.fullname.presence || 'WhatsApp participant'} — WhatsApp conversation"
      ticket = Ticket.new(
        title: title[0, 200], group_id: team.id, customer_id: customer.id, state_id: state.id, owner_id: @actor.id,
        wasalx_reference: plan.fetch('reference'), wasalx_correlation_key: plan.fetch('correlation_key'),
        wasalx_group_id: plan.fetch('chat_id'), wasalx_connection_id: plan.fetch('connection_id'), wasalx_provider: 'META',
        wasalx_bot_conversation: 'true', wasalx_bot_state: 'HUMAN', created_by_id: @actor.id, updated_by_id: @actor.id
      )
      ticket.screen = 'create_middle'
      raise Exceptions::Forbidden unless TicketPolicy.new(@actor, ticket).create?

      ticket.save!
      ticket
    end

    # The login is the one an incoming message uses, so the reply finds this person.
    def customer!(login, name, phone)
      raise Conflict unless login.match?(/\Awasalx-[a-f0-9]{64}\z/)

      customer = User.find_by(login: login)
      unless customer
        role_ids = Role.signup_role_ids
        roles = Role.where(id: role_ids, active: true).to_a
        raise Conflict unless roles.length == role_ids.uniq.length && roles.any? { |role| role.with_permission?('ticket.customer') } &&
                              roles.none? { |role| role.with_permission?(['admin', 'ticket.agent', 'wasalx_service']) }

        customer = User.new(login: login, firstname: name.presence || 'WhatsApp participant', lastname: '', mobile: phone,
                            active: true, password: '', role_ids: role_ids, created_by_id: @actor.id, updated_by_id: @actor.id)
        begin
          User.transaction(requires_new: true) { customer.save! }
        rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
          # An incoming message can create the same person first.
          customer = User.find_by(login: login)
        end
      end
      raise Conflict unless customer&.active && customer.permissions?('ticket.customer') &&
                            !customer.permissions?(['ticket.agent', 'admin.*']) && !ServiceIdentity.automation?(customer)

      customer
    end

    # Marked as already handled by the provider side, so saving it never sends it.
    def template_article(ticket, template, selection, operation)
      body = template.fetch('text').gsub(/\{\{([0-9]{1,2})\}\}/) { selection[:parameters].fetch(Regexp.last_match(1).to_i - 1) }
      Ticket::Article.create!(
        ticket_id: ticket.id, body: body, content_type: 'text/plain', internal: false,
        sender: Ticket::Article::Sender.find_by!(name: 'Agent'), type: Ticket::Article::Type.find_by!(name: 'wasalx group message'),
        preferences: { 'wasalx_origin' => 'provider', 'wasalx_template_operation_id' => operation },
        created_by_id: @actor.id, updated_by_id: @actor.id
      )
    end

    def pending!(operation, kind, ticket, article, created:)
      record!(operation, kind, ticket, { 'state' => 'PENDING', 'article_id' => article.id.to_s, 'created' => created,
                                         'attempted_at' => Time.now.utc.iso8601 })
    end

    def deliver(row, path, payload)
      delivery = remote(path, payload.merge(request_token: row.operation_id))
      applied(row, delivery)
    rescue Client::RequestFailed => e
      # The platform rejected this only attempt inside its own transaction.
      return not_applied(row, reason(e)) if !e.retryable? && (400..499).cover?(e.http_status.to_i)

      resume(row)
    end

    def resume(row)
      result = row.result
      return public_result(row) unless result['state'] == 'PENDING'

      ticket = Ticket.find(row.ticket_id)
      delivery = remote('ticket-templates/status', target(ticket).merge(request_token: row.operation_id)).fetch('delivery')
      return applied(row, delivery) if delivery
      return not_applied(row, 'NOT_ADMITTED') if Time.now.utc - Time.iso8601(result.fetch('attempted_at')) > SETTLED_AFTER

      { state: 'UNKNOWN' }
    rescue Client::RequestFailed
      { state: 'UNKNOWN' }
    end

    def applied(row, delivery)
      settle(row) do |ticket, result|
        if ticket.state.state_type.name == 'closed' || ticket.wasalx_bot_state != 'HUMAN'
          state = Ticket::State.where(state_type_id: Ticket::StateType.where(name: 'open').select(:id), active: true).order(:id).first!
          ticket.update!(state_id: state.id, wasalx_bot_state: 'HUMAN', updated_by_id: @actor.id)
        end
        { result: result.merge('state' => 'APPLIED', 'delivery_id' => delivery.fetch('id'), 'delivery_state' => delivery.fetch('state')) }
      end
    end

    # Remove only what this operation added. Anything newer in the case stays.
    def not_applied(row, reason)
      settle(row) do |ticket, result|
        articles = Ticket::Article.where(ticket_id: ticket.id).order(:id).pluck(:id).map(&:to_s)
        if result['created'] && articles == [result['article_id']]
          ticket.destroy!
        else
          Ticket::Article.find_by(id: result['article_id'].to_i, ticket_id: ticket.id)&.destroy!
        end
        cancelled = row.kind == START ? { kind: 'CANCELLED_CREATE_TICKET', ticket_id: nil } : { kind: 'CANCELLED' }
        cancelled.merge(result: refusal(reason))
      end
    end

    def settle(row)
      Transaction.execute do
        lock!(row.operation_id)
        row.reload
        if row.result['state'] == 'PENDING'
          ticket = Ticket.find(row.ticket_id)
          ticket.lock!
          row.update!(yield(ticket, row.result))
        end
        public_result(row)
      end
    end

    def existing_case(operation, ticket_id)
      ticket = Ticket.find_by(id: ticket_id)
      unless ticket && TicketPolicy.new(@actor, ticket).agent_read_access?
        return refuse_unadmitted(operation, 'CANCELLED_CREATE_TICKET', nil, 'CONVERSATION_EXISTS')
      end

      Transaction.execute do
        lock!(operation)
        raise Conflict if WasalxTicketOperation.exists?(operation_id: operation)

        public_result(record!(operation, START, ticket, { 'state' => 'EXISTING' }))
      end
    end

    def refuse_unadmitted(operation, kind, ticket, reason)
      Transaction.execute do
        lock!(operation)
        raise Conflict if WasalxTicketOperation.exists?(operation_id: operation)

        record_refusal(operation, kind, ticket, reason)
      end
    end

    def record_refusal(operation, kind, ticket, reason)
      public_result(record!(operation, kind, ticket, refusal(reason)))
    end

    def refusal(reason)
      { 'state' => 'NOT_APPLIED', 'effect' => 'NONE', 'terminal' => true, 'reason' => reason }
    end

    def record!(operation, kind, ticket, result)
      WasalxTicketOperation.create!(
        operation_id: operation, portal_user_id: @envelope.fetch('actor').fetch('user_id'), native_user_id: @actor.id,
        ticket_id: ticket&.id, kind: kind, request_sha256: request_digest, result: result
      )
    end

    def request_digest
      ServiceIdentity.digest({ operation: @envelope.fetch('operation'), input: @input })
    end

    # Any earlier use of the operation ID must be this person's same request.
    def find_operation(operation, kind, ticket = nil, request: true)
      row = WasalxTicketOperation.find_by(operation_id: operation)
      return unless row

      cancelled = kind == START ? 'CANCELLED_CREATE_TICKET' : 'CANCELLED'
      raise Conflict unless [kind, cancelled].include?(row.kind) && row.native_user_id == @actor.id &&
                            row.portal_user_id == @envelope.fetch('actor').fetch('user_id') && (ticket.nil? || row.ticket_id == ticket.id)
      raise Conflict if request && row.result['reason'] != 'CANCELLED' && row.request_sha256 != request_digest

      row
    end

    def public_result(row)
      result = row.result
      return result.slice('state', 'effect', 'terminal', 'reason') if result['state'] == 'NOT_APPLIED'

      ticket = Ticket.find(row.ticket_id)
      raise Exceptions::Forbidden unless TicketPolicy.new(@actor, ticket).agent_read_access?

      { state: result.fetch('state'), ticket_id: ticket.id.to_s, ticket_number: ticket.number.to_s,
        delivery_state: result['delivery_state'] }.compact
    end

    def starting?(ticket)
      WasalxTicketOperation.where(ticket_id: ticket.id, kind: START).any? do |row|
        row.result['state'] == 'PENDING' && Time.now.utc - Time.iso8601(row.result.fetch('attempted_at')) <= SETTLED_AFTER
      end
    end

    def teams
      full = @actor.group_ids_access('full')
      Group.where(id: @actor.group_ids_access('create'), active: true).order(:name).select { |group| full.include?(group.id) }
    end

    def writable?(ticket)
      TicketPolicy.new(@actor, ticket).agent_update_access? && @actor.group_ids_access('full').include?(ticket.group_id)
    end

    def whatsapp_ticket!(write: false)
      ticket = Ticket.find(id!(@input['ticket_id']))
      raise Exceptions::Forbidden unless write ? writable?(ticket) : TicketPolicy.new(@actor, ticket).agent_read_access?
      raise ArgumentError unless ticket.wasalx_provider == 'META' && ticket.wasalx_bot_conversation.to_s == 'true'

      ticket
    end

    def target(ticket)
      { connection_id: uuid!(ticket.wasalx_connection_id), group_id: ticket.wasalx_group_id.to_s, ticket_id: ticket.id }
    end

    def remote(path, payload)
      result = Client.post("#{API}#{path}", { tenant_id: @envelope.fetch('tenant_id') }.merge(payload),
                           scope: 'zammad:outbound', actor: GroupWorkspace.actor_claims(@actor))
      raise Client::TemporaryRequestFailed, 'WasalX returned an invalid result' unless result.is_a?(Hash)

      result
    end

    def reason(error)
      return 'UNAVAILABLE' unless (400..499).cover?(error.http_status.to_i) && !error.retryable?

      REASONS.fetch(error.code, 'REFUSED')
    end

    # The ID carries the digest of the text the agent saw. A changed template is refused.
    def present_template(row)
      { id: "#{row.fetch('id')}.#{row.fetch('semanticSha256')}", name: row.fetch('name'), language: row.fetch('language'),
        body: row.fetch('text'), variables: row.fetch('parameterCount') }
    end

    # Same limits as the platform template send.
    def selection!
      match = @input['template_id'].is_a?(String) && @input['template_id'].match(/\A([0-9]{1,32})\.([a-f0-9]{64})\z/)
      values = @input['variables']
      raise ArgumentError unless match && values.is_a?(Array) && values.length <= 20 && JSON.generate(values).bytesize <= 12_000
      raise ArgumentError unless values.all? { |value| variable?(value) }

      { template_id: match[1], template_sha256: match[2], parameters: values }
    end

    def variable?(value)
      value.is_a?(String) && value.length.between?(1, 1024) && !value.match?(/\A\p{Z}|\p{Z}\z|[\p{Cc}\p{Cf}]/)
    end

    def phone!(value)
      raise ArgumentError unless value.is_a?(String) && value.length <= 40

      phone = value.tr('٠-٩', '0-9').gsub(/[\p{Z}\p{Cf}().-]/, '').sub(/\A00/, '+')
      raise ArgumentError unless phone.match?(/\A\+[1-9][0-9]{6,14}\z/)

      phone
    end

    def lock!(key)
      Ticket.connection.execute("SELECT pg_advisory_xact_lock(#{Digest::SHA256.hexdigest(key)[0, 15].to_i(16)})")
    end

    def keys!(allowed)
      raise ArgumentError unless @input.is_a?(Hash) && (@input.keys - allowed).empty?
    end

    def id!(value)
      raise ArgumentError unless value.is_a?(String) && value.match?(/\A[1-9][0-9]{0,15}\z/)

      value.to_i
    end

    def uuid!(value)
      raise ArgumentError unless value.is_a?(String) && PortalDelegation::UUID.match?(value)

      value.downcase
    end

    def text!(value, maximum, blank: false)
      raise ArgumentError unless value.is_a?(String) && value.length <= maximum && !value.match?(/[\p{Cc}\p{Cf}]/) &&
                                 (blank || value.strip.present?)

      value.strip
    end
  end
end
