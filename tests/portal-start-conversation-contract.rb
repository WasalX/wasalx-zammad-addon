# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require 'minitest/autorun'
require 'json'
require 'time'

class Object
  def present?; !(respond_to?(:empty?) ? empty? : !self); end
  def presence; self if present?; end
end

module Exceptions
  class Forbidden < StandardError; end
end

module ActiveRecord
  class RecordNotFound < StandardError; end
  class RecordNotUnique < StandardError; end
  class RecordInvalid < StandardError; end
end

# A small in-memory stand-in for the native records this class touches.
class Record
  class Scope < Array
    def order(*) = self.class.new(self)
    def select(field = nil, &block) = block ? self.class.new(super(&block)) : map { |row| row.public_send(field) }
    def pluck(field) = map { |row| row.public_send(field) }
    def first! = first || raise(ActiveRecord::RecordNotFound)
  end

  class << self
    def rows = (@rows ||= [])
    def rows=(value)
      @rows = value
    end
    def where(**conditions)
      Scope.new(rows.select { |row| conditions.all? { |key, value| Array(value).include?(row.public_send(key)) } })
    end
    def find_by(**conditions) = where(**conditions).first
    def find_by!(**conditions) = find_by(**conditions) || raise(ActiveRecord::RecordNotFound)
    def find(id) = find_by(id: id) || raise(ActiveRecord::RecordNotFound)
    def exists?(**conditions) = where(**conditions).any?
    def create!(**attributes) = new(**attributes).tap(&:save!)
    def transaction(**) = yield
  end

  def initialize(**attributes)
    @attributes = attributes
  end

  def save!
    @attributes[:id] ||= (Record.sequence += 1)
    self.class.rows << self unless self.class.rows.include?(self)
  end

  def update!(values) = @attributes.merge!(values)
  def destroy! = self.class.rows.delete(self)
  def reload = self
  def lock! = self
  def method_missing(name, *arguments)
    name.end_with?('=') ? @attributes[name.to_s.chomp('=').to_sym] = arguments.first : @attributes[name]
  end
  def respond_to_missing?(*) = true
  def dup_state = @attributes.dup

  class << self
    attr_accessor :sequence
  end
end

class Group < Record; end
class Role < Record
  def self.signup_role_ids = [1]
  def with_permission?(value) = Array(value).include?('ticket.customer')
end
class User < Record
  def fullname = [firstname, lastname].compact.join(' ').strip
  def permissions?(value) = (Array(value) & granted).any?
  def granted = self[:granted] || ['ticket.customer']
  def [](key) = dup_state[key]
  def group_ids_access(kind) = (self[:access] || {}).fetch(kind, [])
end
class WasalxTicketOperation < Record; end
class Ticket < Record
  def self.connection = @connection ||= Object.new.tap { |value| def value.execute(sql) = (sql.match?(/pg_advisory_xact_lock\(\d+\)/) or raise sql) }
  def number = "70#{id}"
  def destroy! = (Ticket::Article.rows.reject! { |row| row.ticket_id == id }; super)
  def state = State.find(state_id)
  class StateType < Record; end
  class State < Record
    def state_type = StateType.find(state_type_id)
  end
  class Article < Record
    class Sender < Record; end
    class Type < Record; end
  end
end
TicketPolicy = Struct.new(:actor, :ticket) do
  def create? = actor.group_ids_access('create').include?(ticket.group_id)
  def agent_read_access? = actor.group_ids_access('read').include?(ticket.group_id)
  def agent_update_access? = actor.group_ids_access('change').include?(ticket.group_id)
end

STORES = [Group, Role, User, WasalxTicketOperation, Ticket, Ticket::StateType, Ticket::State, Ticket::Article,
          Ticket::Article::Sender, Ticket::Article::Type].freeze
module Transaction
  def self.execute
    before = STORES.to_h { |store| [store, store.rows.dup] }
    yield
  rescue StandardError
    before.each { |store, rows| store.rows = rows }
    raise
  end
end

module Wasalx
  module ServiceIdentity
    def self.digest(value) = Digest::SHA256.hexdigest(JSON.generate(value))
    def self.automation?(_user) = false
  end
  module GroupWorkspace
    def self.actor_claims(actor) = { user_id: actor.id, group_ids: actor.group_ids_access('read') }
  end
  class Client
    class RequestFailed < StandardError
      attr_reader :http_status, :code
      def initialize(message = nil, http_status: nil, code: nil)
        super(message)
        @http_status, @code = http_status, code
      end
      def retryable? = false
    end
    class TemporaryRequestFailed < RequestFailed
      def retryable? = true
    end
    class PermanentRequestFailed < RequestFailed; end
    class << self
      attr_accessor :replies, :calls
      def post(path, payload, scope:, actor:)
        name = path.delete_prefix('/internal/v1/zammad/')
        raise 'unsigned call' unless scope == 'zammad:outbound' && actor[:user_id]
        calls << [name, payload]
        reply = replies.fetch(name)
        reply = reply.call(payload) if reply.respond_to?(:call)
        reply.is_a?(Exception) ? raise(reply) : reply
      end
    end
  end
end
require_relative '../zammad-package/lib/wasalx/portal_delegation'
require_relative '../zammad-package/lib/wasalx/portal_start_conversation'

class PortalStartConversationContract < Minitest::Test
  CONNECTION = '11111111-1111-4111-8111-111111111111'.freeze
  OPERATION = '22222222-2222-4222-8222-222222222222'.freeze
  SHA = 'a' * 64
  DELIVERY = { 'id' => '33333333-3333-4333-8333-333333333333', 'state' => 'QUEUED' }.freeze
  TEMPLATE = { 'id' => '441', 'name' => 'order_update', 'language' => 'en', 'text' => 'Hello {{1}}, order {{2}}',
               'parameterCount' => 2, 'semanticSha256' => SHA }.freeze

  def setup
    STORES.each { |store| store.rows = [] }
    Record.sequence = 1000
    Group.create!(id: 2, name: 'Support', active: true)
    Group.create!(id: 3, name: 'Read only', active: true)
    Role.create!(id: 1, active: true)
    Ticket::StateType.create!(id: 1, name: 'open')
    Ticket::StateType.create!(id: 2, name: 'closed')
    Ticket::State.create!(id: 11, name: 'open', state_type_id: 1, active: true)
    Ticket::State.create!(id: 12, name: 'closed', state_type_id: 2, active: true)
    Ticket::Article::Sender.create!(name: 'Agent')
    Ticket::Article::Type.create!(name: 'wasalx group message')
    @actor = User.create!(id: 5, granted: ['ticket.agent'],
                          access: { 'full' => [2], 'create' => [2, 3], 'read' => [2, 3], 'change' => [2] })
    Wasalx::Client.calls = []
    @replies = Wasalx::Client.replies = {
      'conversation-starts/prepare' => { 'state' => 'READY', 'connection_id' => CONNECTION, 'chat_id' => '15558887001', 'ticket_id' => nil,
                                         'correlation_key' => 'c' * 64, 'reference' => 'BOT-CCCCCCCCCCCC',
                                         'customer_login' => "wasalx-#{'d' * 64}", 'template' => TEMPLATE },
      'conversation-starts/send' => DELIVERY, 'ticket-templates/send' => DELIVERY,
      'ticket-templates/status' => { 'delivery' => nil },
      'ticket-templates/catalog' => { 'window' => 'CLOSED', 'templates' => [TEMPLATE] }
    }
  end

  def call(operation, input, actor: @actor, portal: 'user-1')
    Wasalx::PortalStartConversation.new(actor: actor, envelope: {
      'operation' => operation, 'tenant_id' => 'tenant', 'actor' => { 'user_id' => portal }, 'input' => input
    }).call
  end

  def start(**changes)
    call('CONVERSATION_START', { 'operation_id' => OPERATION, 'connection_id' => CONNECTION, 'to' => '+1 (555) 888-7001',
                                 'customer_name' => 'Test Person', 'template_id' => "441.#{SHA}", 'variables' => %w[Test 42],
                                 'team_id' => '2' }.merge(changes.transform_keys(&:to_s)))
  end

  def sends = Wasalx::Client.calls.count { |name, _| name.end_with?('/send') }
  def failed(status, code = nil)
    type = status >= 500 ? Wasalx::Client::TemporaryRequestFailed : Wasalx::Client::PermanentRequestFailed
    type.new('refused', http_status: status, code: code)
  end
  def refused(reason) = { 'state' => 'NOT_APPLIED', 'effect' => 'NONE', 'terminal' => true, 'reason' => reason }
  def ticket!(**changes)
    Ticket.create!(**{ id: 700, group_id: 2, state_id: 11, wasalx_provider: 'META', wasalx_bot_conversation: 'true', wasalx_bot_state: 'HUMAN',
                       wasalx_connection_id: CONNECTION, wasalx_group_id: '15558887001' }.merge(changes))
  end

  def test_options_are_bounded_and_list_only_usable_teams
    @replies['conversation-starts/options'] = {
      'connections' => [{ 'id' => CONNECTION, 'name' => 'Main', 'phone' => '+15550000000', 'templates' => true, 'secret' => 'hidden' }],
      'connection_id' => CONNECTION, 'templates_state' => 'READY', 'templates' => [TEMPLATE]
    }
    result = call('CONVERSATION_START_OPTIONS', { 'query' => ' order ' })
    assert_equal [{ 'id' => CONNECTION, 'name' => 'Main', 'phone' => '+15550000000', 'templates' => true }], result[:connections]
    assert_equal [{ id: '2', name: 'Support' }], result[:teams]
    assert_equal [{ id: "441.#{SHA}", name: 'order_update', language: 'en', body: 'Hello {{1}}, order {{2}}', variables: 2 }], result[:templates]
    assert_equal({ tenant_id: 'tenant', query: 'order' }, Wasalx::Client.calls.last.last)
    assert_raises(ArgumentError) { call('CONVERSATION_START_OPTIONS', { 'other' => 1 }) }
  end

  def test_start_creates_one_case_and_sends_once
    result = start
    ticket = Ticket.rows.fetch(0)
    assert_equal({ state: 'APPLIED', ticket_id: ticket.id.to_s, ticket_number: ticket.number, delivery_state: 'QUEUED' }, result)
    assert_equal [5, 2, 'HUMAN', 'true', 'META', '15558887001', 'c' * 64],
                 [ticket.owner_id, ticket.group_id, ticket.wasalx_bot_state, ticket.wasalx_bot_conversation, ticket.wasalx_provider,
                  ticket.wasalx_group_id, ticket.wasalx_correlation_key]
    assert_equal 'Test Person — WhatsApp conversation', ticket.title
    customer = User.find(ticket.customer_id)
    assert_equal ["wasalx-#{'d' * 64}", '+15558887001'], [customer.login, customer.mobile]
    article = Ticket::Article.rows.fetch(0)
    assert_equal 'Hello Test, order 42', article.body
    assert_equal 'provider', article.preferences['wasalx_origin'], 'The article itself must never be sent'
    payload = Wasalx::Client.calls.last.last
    assert_equal [OPERATION, ticket.id, customer.id], payload.values_at(:request_token, :ticket_id, :customer_id)

    assert_equal result, start
    assert_equal result, call('CONVERSATION_START_RECEIPT', { 'operation_id' => OPERATION })
    assert_equal [1, 1, 1], [sends, Ticket.rows.length, Ticket::Article.rows.length]
    assert_raises(Wasalx::PortalStartConversation::Conflict) { start(variables: %w[Other 42]) }
    assert_raises(Wasalx::PortalStartConversation::Conflict) { call('CONVERSATION_START_RECEIPT', { 'operation_id' => OPERATION }, portal: 'user-2') }
  end

  def test_unknown_outcome_is_resolved_by_receipt_without_a_second_send
    @replies['conversation-starts/send'] = failed(503)
    assert_equal({ state: 'UNKNOWN' }, start)
    assert_equal({ state: 'UNKNOWN' }, start)
    assert_equal({ state: 'UNKNOWN' }, call('CONVERSATION_START_RECEIPT', { 'operation_id' => OPERATION, 'action' => 'CANCEL_IF_UNADMITTED' }))
    @replies['ticket-templates/status'] = { 'delivery' => DELIVERY }
    assert_equal 'APPLIED', call('CONVERSATION_START_RECEIPT', { 'operation_id' => OPERATION })[:state]
    assert_equal [1, 1], [sends, Ticket.rows.length]
  end

  def test_send_that_never_arrived_is_closed_after_its_token_expired
    @replies['conversation-starts/send'] = failed(503)
    start
    row = WasalxTicketOperation.rows.fetch(0)
    row.result['attempted_at'] = (Time.now.utc - 181).iso8601
    @replies['ticket-templates/status'] = failed(503)
    assert_equal({ state: 'UNKNOWN' }, call('CONVERSATION_START_RECEIPT', { 'operation_id' => OPERATION }))
    assert_equal 1, Ticket.rows.length
    @replies['ticket-templates/status'] = { 'delivery' => nil }
    assert_equal refused('NOT_ADMITTED'), call('CONVERSATION_START_RECEIPT', { 'operation_id' => OPERATION })
    assert_equal [0, nil, 'CANCELLED_CREATE_TICKET'], [Ticket.rows.length, row.ticket_id, row.kind]
    assert_equal refused('NOT_ADMITTED'), start
    assert_equal 1, sends
  end

  def test_refusals_leave_no_case_and_keep_the_reason
    { 'conversation-starts/prepare' => 'META_TICKET_TEMPLATE_PAYMENT_RESPONSIBILITY_REQUIRED',
      'conversation-starts/send' => 'CONVERSATION_START_NUMBER_UNAVAILABLE' }.each do |path, code|
      setup
      @replies[path] = failed(409, code)
      expected = refused(Wasalx::PortalStartConversation::REASONS.fetch(code))
      assert_equal expected, start
      assert_equal expected, call('CONVERSATION_START_RECEIPT', { 'operation_id' => OPERATION })
      assert_empty Ticket.rows + Ticket::Article.rows
    end
    setup
    @replies['conversation-starts/prepare'] = failed(503)
    assert_equal refused('UNAVAILABLE'), start
  end

  def test_refused_start_keeps_a_case_the_customer_wrote_in
    @replies['conversation-starts/send'] = lambda do |payload|
      Ticket::Article.create!(ticket_id: payload[:ticket_id], body: 'Synthetic incoming message')
      failed(409)
    end
    assert_equal refused('REFUSED'), start
    assert_equal [1, ['Synthetic incoming message']], [Ticket.rows.length, Ticket::Article.rows.map(&:body)]
  end

  def test_open_conversation_is_returned_and_nothing_is_sent
    ticket!
    @replies['conversation-starts/prepare'] = { 'state' => 'EXISTING', 'ticket_id' => 700 }
    expected = { state: 'EXISTING', ticket_id: '700', ticket_number: '70700' }
    assert_equal expected, start
    assert_equal expected, call('CONVERSATION_START_RECEIPT', { 'operation_id' => OPERATION })
    assert_equal [0, 1], [sends, Ticket.rows.length]
    Ticket.rows.fetch(0).update!(group_id: 9)
    assert_equal refused('CONVERSATION_EXISTS'), start(operation_id: OPERATION.tr('2', '4')), 'A hidden case is not disclosed'
  end

  def test_closed_window_case_is_reused_and_reopened
    ticket!(state_id: 12, wasalx_bot_state: 'RESOLVED')
    @replies['conversation-starts/prepare']['ticket_id'] = 700
    assert_equal({ state: 'APPLIED', ticket_id: '700', ticket_number: '70700', delivery_state: 'QUEUED' }, start)
    assert_equal [1, 'open', 'HUMAN'], [Ticket.rows.length, Ticket.find(700).state.name, Ticket.find(700).wasalx_bot_state]
  end

  def test_two_simultaneous_starts_share_one_case
    @replies['conversation-starts/send'] = failed(503)
    start
    assert_equal 'EXISTING', start(operation_id: OPERATION.tr('2', '4'))[:state]
    assert_equal [1, 1], [sends, Ticket.rows.length]
  end

  def test_start_requires_team_access_and_valid_input
    assert_raises(Exceptions::Forbidden) { start(team_id: '3') }
    [{ to: '0501234567' }, { to: '+0123456789' }, { template_id: '441' }, { variables: ["line\nbreak", '1'] }, { variables: [' x', '1'] },
     { customer_name: "a\u0000" }, { operation_id: 'x' }, { extra: true }].each { |bad| assert_raises(ArgumentError, bad.inspect) { start(**bad) } }
    assert_empty Wasalx::Client.calls
    start(to: "\u200e00٩٦٦ 50-123-4567")
    assert_equal '+966501234567', Wasalx::Client.calls.first.last[:phone]
  end

  def test_ticket_template_requires_a_closed_window_and_update_access
    ticket!
    input = { 'operation_id' => OPERATION, 'ticket_id' => '700', 'template_id' => "441.#{SHA}", 'variables' => %w[Test 42] }
    assert_equal 'CLOSED', call('TICKET_TEMPLATE_LIST', { 'ticket_id' => '700' })[:window]
    result = call('TICKET_TEMPLATE_SEND', input)
    assert_equal({ state: 'APPLIED', ticket_id: '700', ticket_number: '70700', delivery_state: 'QUEUED' }, result)
    assert_equal result, call('TICKET_TEMPLATE_SEND', input)
    assert_equal result, call('TICKET_TEMPLATE_RECEIPT', { 'operation_id' => OPERATION, 'ticket_id' => '700' })
    assert_equal [1, ['Hello Test, order 42']], [sends, Ticket::Article.rows.map(&:body)]

    second = input.merge('operation_id' => OPERATION.tr('2', '4'))
    assert_equal refused('TEMPLATE_CHANGED'), call('TICKET_TEMPLATE_SEND', second.merge('variables' => ['one']))
    @replies['ticket-templates/catalog'] = { 'window' => 'OPEN', 'templates' => [] }
    assert_equal refused('WINDOW_NOT_CLOSED'), call('TICKET_TEMPLATE_SEND', second.merge('operation_id' => OPERATION.tr('2', '5')))
    @actor.update!(access: { 'full' => [], 'create' => [], 'read' => [2], 'change' => [2] })
    assert_raises(Exceptions::Forbidden) { call('TICKET_TEMPLATE_SEND', second.merge('operation_id' => OPERATION.tr('2', '6'))) }
    assert_equal 1, sends
  end

  def test_templates_are_offered_only_to_staff_who_may_send_them
    ticket!
    @actor.update!(access: { 'full' => [], 'create' => [], 'read' => [2], 'change' => [2] })
    assert_equal({ window: 'UNKNOWN', templates: [] }, call('TICKET_TEMPLATE_LIST', { 'ticket_id' => '700' }))
    assert_empty Wasalx::Client.calls
    @actor.update!(access: { 'full' => [], 'create' => [], 'read' => [], 'change' => [] })
    assert_raises(Exceptions::Forbidden) { call('TICKET_TEMPLATE_LIST', { 'ticket_id' => '700' }) }
  end

  def test_refused_ticket_template_removes_only_its_article
    ticket!
    Ticket::Article.create!(ticket_id: 700, body: 'Earlier')
    @replies['ticket-templates/send'] = failed(409, 'META_TICKET_TEMPLATE_ACCOUNT_RETIRED')
    input = { 'operation_id' => OPERATION, 'ticket_id' => '700', 'template_id' => "441.#{SHA}", 'variables' => %w[Test 42] }
    assert_equal refused('ACCOUNT_RETIRED'), call('TICKET_TEMPLATE_SEND', input)
    assert_equal [1, ['Earlier']], [Ticket.rows.length, Ticket::Article.rows.map(&:body)]
  end

  def test_cancelled_unknown_operation_fences_the_late_request
    receipt = { 'operation_id' => OPERATION }
    assert_equal({ state: 'UNKNOWN' }, call('CONVERSATION_START_RECEIPT', receipt))
    assert_equal refused('CANCELLED'), call('CONVERSATION_START_RECEIPT', receipt.merge('action' => 'CANCEL_IF_UNADMITTED'))
    assert_equal refused('CANCELLED'), start
    assert_empty Ticket.rows
    assert_equal 0, sends
  end
end
