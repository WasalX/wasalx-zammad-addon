# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require 'minitest/autorun'
class Object
  def blank? = respond_to?(:empty?) ? !!empty? : !self
  def present? = !blank?
  def presence = present? ? self : nil
end
class NilClass
  def to_h = {}
end
class Hash
  def to_query = URI.encode_www_form(self)
end
module ActiveRecord
  class QueryCanceled < StandardError; end
end
module Arel
  def self.sql(text) = text
end
class TicketPolicy
  ReadScope = Struct.new(:actor) do
    def resolve = actor.permitted
  end
end
module ActionController
  class Base
    Helpers = Struct.new(:unused) { def strip_tags(value) = value.scan(/<[^>]*>|([^<]+)/).join }
    def self.helpers = Helpers.new
  end
end
require_relative '../zammad-package/lib/wasalx/client'
require_relative '../zammad-package/lib/wasalx/portal_conversations'

class PortalConversationsContract < Minitest::Test
  CONNECTION = '12000000-0000-4000-8000-000000000001'.freeze
  GROUPS = %w[13000000-0000-4000-8000-000000000009 13000000-0000-4000-8000-000000000005].freeze
  Named = Struct.new(:name)
  State = Struct.new(:name, :state_type)
  Person = Struct.new(:id, :fullname, :mobile, :phone, :email, keyword_init: true)
  Article = Struct.new(:id, :internal, :sender, :preferences, :outbound, keyword_init: true) do
    def wasalx_agent_outbound? = outbound == true
  end
  Ticket = Struct.new(:id, :number, :title, :created_at, :state, :group, :group_id, :owner, :owner_id, :customer, :wasalx_connection_id,
    :wasalx_group_id, :wasalx_channel, :wasalx_conversation_id, :wasalx_message_id,
    :wasalx_bot_conversation, :wasalx_bot_state, :wasalx_bot_keep_open, :wasalx_delivery_status, keyword_init: true)

  class Workspace
    attr_reader :requests
    def initialize(items: [], covered: [], error: nil, orders: true)
      @items, @covered, @error, @orders, @requests = items, covered, error, orders, []
    end

    # The same keysets as the control API: older instants, then smaller identifiers; for the longest wait the other way round.
    def conversations(request)
      @requests << request
      raise @error if @error
      raise Wasalx::Client::PermanentRequestFailed.new('synthetic', http_status: 400) if request.key?(:order) && !@orders
      before = request[:before]
      return answer(request, longest_waits(before)) if request[:order] == 'LONGEST_WAIT'
      items = @items.sort_by { |item| item.values_at('last_at', 'id') }.reverse.select do |item|
        next true unless before
        item['last_at'] < before[:at] || item['last_at'] == before[:at] && (before[:id].nil? || item['id'] < before[:id])
      end
      answer(request, items)
    end

    private

    def longest_waits(after)
      @items.sort_by { |item| item.values_at('waiting_since', 'id') }.select do |item|
        after.nil? || item['waiting_since'] > after[:at] || item['waiting_since'] == after[:at] && (after[:id].nil? || item['id'] > after[:id])
      end
    end

    def answer(request, items)
      matching = request[:limit].positive? ? @items.length : 0
      { 'items' => items.first(request[:limit]), 'counts' => { 'waiting' => matching, 'mine' => 0, 'all' => matching },
        'covered' => @covered, 'connections' => [{ 'id' => CONNECTION, 'name' => 'Main line' }] }
    end
  end

  # Only the native queries are replaced; validation, merging, cursors and projection are the shipped code.
  class FixtureList < Wasalx::PortalConversations
    def initialize(workspace:, tickets: {}, last: {}, waits: {}, emails: [], counts: { 'waiting' => 1, 'mine' => 1, 'all' => 1 }, **options)
      super(**options)
      @workspace = workspace
      @tickets, @last, @waits, @emails, @native_counts = tickets, last, waits, emails, counts
    end

    def list = super(@workspace)

    private

    def bounded = yield
    def owned_group_references = []
    def team_names(ids) = ids.include?('7') ? { '7' => 'Partners' } : {}
    def last_messages(_ids) = @last
    def waiting(_ids) = @waits
    def tags(_ids) = { 1 => ['VIP'] }
    def email_ids(_ids) = @emails

    def describe_tickets(ids)
      ids.to_h { |id| [id.to_s, ticket_item(@tickets.fetch(id).first, @last[id], @waits[id], tags(ids).fetch(id, []), @emails.include?(id))] }
    end
  end

  class List < FixtureList
    private

    def ticket_counts_page = @native_counts

    def ticket_page
      return longest_ticket_waits if longest_wait?
      rows = @tickets.map { |id, (_ticket, at)| [id, at] }.sort_by { |id, at| [at, id] }.reverse
      if cursor
        rows = rows.select do |id, at|
          cursor[:source] == 'ticket' ? ([at, id] <=> [cursor[:at], cursor[:id].to_i]).negative? : at < cursor[:at]
        end
      end
      rows.first(limit + 1)
    end

    def longest_ticket_waits
      rows = @waits.map { |id, wait| [id, wait[:since]] }.sort_by { |id, since| [since, id] }
      if cursor
        rows = rows.select do |id, since|
          cursor[:source] == 'ticket' ? ([since, id] <=> [cursor[:at], cursor[:id].to_i]).positive? : since > cursor[:at]
        end
      end
      rows.first(limit + 1)
    end
  end

  # Exercise the shipped page, keyset and counts against the same scoped records.
  class NativeList < FixtureList
    private

    def state(scope, closed:) = scope.where(closed: closed)
    def last_message_sql = 'last_message'
    def sender_id(name) = name
    def article_type_id(name) = name
    def limit_next_query! = nil
  end

  Agent = Struct.new(:id, :permitted) do
    def group_ids_access(mode) = mode == 'read' ? [3] : []
  end

  class Scope < Array
    def joins(*) = self
    def order(*) = Scope.new(sort_by { |row| row.values_at(:at, :id) }.reverse)
    def limit(size) = Scope.new(first(size))
    def pluck(*) = map { |row| row.values_at(:id, :at) }
    def or(other) = Scope.new(self | other)

    def where(sql = nil, *bind, **columns)
      Scope.new(select do |row|
        case sql
        when nil then columns.all? { |key, value| Array(value).include?(row.fetch(key)) }
        when Wasalx::PortalConversations::WHATSAPP then row[:whatsapp]
        when Wasalx::PortalConversations::DIRECT then row[:direct]
        when "NOT (#{Wasalx::PortalConversations::WHATSAPP})" then !row[:whatsapp]
        when "NOT (#{Wasalx::PortalConversations::GENERIC_CHANNEL_SQL})" then !row[:channel]
        when /SELECT article.type_id/ then row[:type] == bind.fetch(0)
        when /UPPER\(BTRIM\(tickets.wasalx_channel.* = \?\z/ then row[:channel] == bind.fetch(0)
        when 'last_message.sender_id = ?' then row[:sender] == bind.fetch(0)
        when /tickets.id\) < / then (row.values_at(:at, :id) <=> ["#{bind.fetch(0)}Z", bind.fetch(1)]).negative?
        else raise "Unexpected condition: #{sql}"
        end
      end)
    end
  end

  def at(second) = format('2026-12-01T10:00:%02d.000000Z', second)

  def ticket(id, **attributes)
    Ticket.new(**{ id: id, number: "100#{id}", title: "Case #{id}", created_at: Time.utc(2026, 12, 1, 9), state: State.new('open', Named.new('open')),
      group: Named.new('Support'), group_id: 3, owner: Person.new(id: 1, fullname: '-'), owner_id: 1,
      customer: Person.new(id: 9, fullname: 'Synthetic customer') }.merge(attributes))
  end

  def group(id, last_at, **attributes)
    { 'id' => id, 'connection_id' => CONNECTION, 'connection_name' => 'Main line', 'name' => 'Branch', 'team_id' => '7', 'mine' => false,
      'preview' => 'When will it be back?', 'author' => 'Yasir', 'last_sender' => 'customer', 'last_at' => last_at, 'waiting_since' => last_at,
      'unread_count' => 2, 'delivery_failed' => false }.merge(attributes.transform_keys(&:to_s))
  end

  def list(input = {}, workspace: Workspace.new, **native)
    List.new(actor: Person.new(id: 12), workspace: workspace, input: { 'view' => 'all' }.merge(input), **native)
  end

  def direct = { wasalx_connection_id: CONNECTION, wasalx_group_id: 'private-chat', wasalx_bot_conversation: 'true' }

  def test_pages_of_every_size_visit_each_conversation_once_in_one_order
    tickets = { 1 => [ticket(1), at(5)], 2 => [ticket(2), at(3)], 3 => [ticket(3), at(5)], 4 => [ticket(4), at(1)] }
    workspace = Workspace.new(items: [group(GROUPS[0], at(5)), group(GROUPS[1], at(3))])
    expected = ['3', '1', GROUPS[0], '2', GROUPS[1], '4']
    (1..7).each do |size|
      seen = []
      cursor = nil
      loop do
        page = list({ 'limit' => size, 'cursor' => cursor }.compact, workspace: workspace, tickets: tickets).list
        assert_operator page[:items].length, :<=, size
        seen.concat(page[:items].map { |item| item[:id] })
        cursor = page[:next_cursor]
        break unless cursor
      end
      assert_equal expected, seen, "page size #{size}"
    end
  end

  # Last messages run against the waits, so the old order would fail every page size.
  def waiting_fixture(**options)
    since = { 1 => at(3), 2 => at(1), 3 => at(3), 4 => at(6) }
    { workspace: Workspace.new(items: [group(GROUPS[0], at(50), waiting_since: at(3)), group(GROUPS[1], at(51), waiting_since: at(2)),
        group('13000000-0000-4000-8000-000000000001', at(52), waiting_since: at(3))], **options),
      tickets: since.keys.to_h { |id| [id, [ticket(id), at(20 + id)]] }, waits: since.transform_values { |value| { since: value, count: 1 } } }
  end

  def pages(size, **fixture)
    seen = []
    cursor = nil
    loop do
      page = list({ 'view' => 'waiting', 'limit' => size, 'cursor' => cursor }.compact, **fixture).list
      seen.concat(page[:items])
      cursor = page[:next_cursor]
      return seen unless cursor
    end
  end

  def test_the_waiting_view_starts_with_the_longest_wait_over_cases_and_groups
    expected = ['2', GROUPS[1], '1', '3', '13000000-0000-4000-8000-000000000001', GROUPS[0], '4']
    (1..8).each do |size|
      fixture = waiting_fixture
      seen = pages(size, **fixture)
      assert_equal expected, seen.map { |item| item[:id] }, "page size #{size}"
      assert_equal seen.map { |item| item[:waiting_since] }.sort, seen.map { |item| item[:waiting_since] }
      assert(fixture[:workspace].requests.all? { |request| request[:order] == 'LONGEST_WAIT' })
    end
  end

  def test_only_a_waiting_list_that_reads_group_chats_asks_for_the_wait_order
    [{ 'view' => 'all' }, { 'view' => 'mine' }, { 'view' => 'waiting', 'closed' => true }, { 'view' => 'waiting', 'kind' => 'private' },
     { 'view' => 'waiting', 'tag' => 'VIP' }].each do |input|
      workspace = Workspace.new
      list(input, workspace: workspace).list
      refute workspace.requests.last.key?(:order), input.inspect
    end
  end

  def test_an_older_control_api_keeps_one_complete_list_by_last_message
    fixture = waiting_fixture(orders: false)
    expected = ['13000000-0000-4000-8000-000000000001', GROUPS[1], GROUPS[0], '4', '3', '2', '1']
    (1..8).each { |size| assert_equal expected, pages(size, **fixture).map { |item| item[:id] }, "page size #{size}" }
    refused = fixture[:workspace].requests.count { |request| request.key?(:order) }
    assert_equal 8, refused, 'only a first page asks again'

    cursor = list({ 'view' => 'waiting', 'limit' => 1 }, **waiting_fixture).list[:next_cursor]
    assert_raises(Wasalx::Client::PermanentRequestFailed) { list({ 'view' => 'waiting', 'cursor' => cursor }, **fixture).list }
  end

  def test_a_waiting_cursor_never_changes_its_order
    old = Base64.urlsafe_encode64(JSON.generate([at(50), 'group', GROUPS[0]]), padding: false)
    page = list({ 'view' => 'waiting', 'cursor' => old }, **waiting_fixture).list
    assert_equal %w[4 3 2 1], page[:items].map { |item| item[:id] }
    cursor = list({ 'view' => 'waiting', 'limit' => 1 }, **waiting_fixture).list[:next_cursor]
    workspace = Workspace.new
    %w[all mine].each { |view| assert_raises(ArgumentError) { list({ 'view' => view, 'cursor' => cursor }, workspace: workspace).list } }
    assert_empty workspace.requests
  end

  def test_other_refusals_are_not_asked_again
    [401, 403, 409].each do |status|
      workspace = Workspace.new(error: Wasalx::Client::PermanentRequestFailed.new('synthetic', http_status: status))
      assert_raises(Wasalx::Client::PermanentRequestFailed) { list({ 'view' => 'waiting' }, workspace: workspace).list }
      assert_equal 1, workspace.requests.length
    end
  end

  def test_case_and_group_rows_have_one_exact_shape
    last = { 1 => { at: Time.utc(2026, 12, 1, 10, 0, 5), preview: 'Hello', sender: 'customer', failed: false } }
    waits = { 1 => { since: at(4), count: 3 } }
    native = ticket(1, **direct, owner: Person.new(id: 12, fullname: 'Agent One'), owner_id: 12, wasalx_bot_state: 'HUMAN', wasalx_delivery_status: 'FAILED_TERMINAL')
    page = list(workspace: Workspace.new(items: [group(GROUPS[0], at(1))]), tickets: { 1 => [native, at(5)] }, last: last, waits: waits).list
    assert_equal({ kind: 'private', channel: 'WHATSAPP', id: '1', ticket_number: '1001', title: 'Case 1', name: 'Synthetic customer', preview: 'Hello', last_sender: 'customer',
      last_at: at(5), waiting_since: at(4), unread: 3, state: 'open', closed: false, team: 'Support', team_id: '3', owner: 'Agent One', owner_id: '12',
      mine: true, bot: false, tags: ['VIP'], connection_id: CONNECTION, connection_name: 'Main line', delivery_failed: true }, page[:items][0])
    assert_equal({ kind: 'group', channel: 'WHATSAPP', id: GROUPS[0], ticket_number: nil, title: 'Branch', name: 'Branch', preview: 'Yasir: When will it be back?',
      last_sender: 'customer', last_at: at(1), waiting_since: at(1), unread: 2, state: nil, closed: false, team: 'Partners', team_id: '7', owner: nil,
      owner_id: nil, mine: false, bot: false, tags: [], connection_id: CONNECTION, connection_name: 'Main line', delivery_failed: false }, page[:items][1])
    assert_nil page[:next_cursor]
    assert_equal({ 'waiting' => 2, 'mine' => 1, 'all' => 2 }, page[:counts])
  end

  def test_group_rows_carry_only_valid_tags
    rows = [group(GROUPS[0], at(2), tags: ['VIP', 'شريك', nil, 7, '', 'a' * 251]), group(GROUPS[1], at(1), tags: { 'VIP' => 1 })]
    page = list(workspace: Workspace.new(items: rows)).list
    assert_equal [['VIP', 'شريك'], []], page[:items].map { |item| item[:tags] }
  end

  def test_kind_follows_the_native_channel_and_a_case_without_a_visible_group_stays_reachable
    tickets = { 1 => [ticket(1), at(4)], 2 => [ticket(2), at(3)], 3 => [ticket(3, wasalx_connection_id: CONNECTION, wasalx_group_id: '1@g.us'), at(2)],
      4 => [ticket(4, wasalx_connection_id: CONNECTION, wasalx_bot_state: 'HUMAN'), at(1)] }
    assert_equal %w[email other other private], list(tickets: tickets, emails: [1]).list[:items].map { |item| item[:kind] }
  end

  def test_generic_non_whatsapp_tickets_are_not_mislabeled_as_whatsapp_or_email
    tickets = {
      1 => [ticket(1), at(5)],
      2 => [ticket(2, **direct, wasalx_channel: 'WHATSAPP', wasalx_conversation_id: 'private-chat'), at(4)],
      3 => [ticket(3, wasalx_connection_id: CONNECTION, wasalx_group_id: '1@g.us', wasalx_channel: 'WHATSAPP', wasalx_conversation_id: '1@g.us'), at(3)],
      4 => [ticket(4, wasalx_connection_id: CONNECTION, wasalx_channel: 'TELEGRAM', wasalx_conversation_id: 'tg-chat-1',
                   wasalx_bot_state: 'BOT', wasalx_delivery_status: 'FAILED_TERMINAL'), at(2)],
      5 => [ticket(5, wasalx_channel: 'WEBCHAT', wasalx_conversation_id: 'wc-1'), at(1)]
    }
    items = list(tickets: tickets, emails: [1, 4, 5]).list[:items]
    assert_equal %w[EMAIL WHATSAPP WHATSAPP TELEGRAM WEBCHAT], items.map { |item| item[:channel] }
    assert_equal %w[email private other other other], items.map { |item| item[:kind] }
    assert_equal [nil, CONNECTION, CONNECTION, nil, nil], items.map { |item| item[:connection_id] }
    assert_equal [nil, 'Main line', 'Main line', nil, nil], items.map { |item| item[:connection_name] }
    assert_equal [false, false, false, false, false], items.map { |item| item[:bot] }
    assert_equal true, items[3][:delivery_failed]

    generic_with_connection = tickets[4].first
    dual_whatsapp = tickets[2].first
    agent = Named.new('Agent')
    articles = [Article.new(id: 1, internal: false, sender: agent, preferences: {}, outbound: true)]
    context = { 'connection_id' => CONNECTION, 'connection_name' => 'Main line', 'service_window_expires_at' => '2026-12-02T10:00:00.000Z' }
    with_client(context) do |calls|
      detail = list.detail(generic_with_connection)
      assert_equal [nil, nil, nil, false], detail.values_at(:window_expires_at, :connection_id, :connection_name, :bot)
      assert_empty list.delivery_states(generic_with_connection, articles)
      assert_empty calls, 'generic non-WhatsApp tickets must not call WhatsApp context or delivery endpoints'

      whatsapp_detail = list.detail(dual_whatsapp)
      assert_equal [CONNECTION, 'Main line'], whatsapp_detail.values_at(:connection_id, :connection_name)
      assert_equal [['/internal/v1/zammad/tickets/2/context', 'zammad:context']], calls
    end

    assert_match(/wasalx_channel/, Wasalx::PortalConversations::WHATSAPP)
    assert_match(/wasalx_channel/, Wasalx::PortalConversations::GENERIC_CHANNEL_SQL)
  end

  def channel_page(input, workspace: Workspace.new(items: [group(GROUPS.first, at(6))]))
    tickets = {
      1 => [ticket(1, wasalx_channel: ' chat_2 ', owner_id: 12), at(2)],
      2 => [ticket(2, **direct), at(3)],
      3 => [ticket(3, **direct, wasalx_channel: 'CHAT_2'), at(2)],
      4 => [ticket(4), at(4)],
      5 => [ticket(5, wasalx_channel: 'EMAIL'), at(5)],
      6 => [ticket(6, wasalx_channel: 'CHAT_2', group_id: 7), at(7)],
      7 => [ticket(7, wasalx_channel: 'CHAT_2'), at(8)],
      8 => [ticket(8, wasalx_channel: 'WHATSAPP'), at(1)]
    }
    emails = [3, 4]
    permitted = tickets.except(7).map do |id, (record, at)|
      { id: id, at: at, group_id: record.group_id, closed: false, owner_id: record.owner_id, sender: id == 1 ? 'Customer' : 'Agent',
        channel: record.wasalx_channel&.strip&.upcase, whatsapp: id == 2, direct: [2, 3].include?(id), type: emails.include?(id) ? 'email' : 'note' }
    end
    NativeList.new(actor: Agent.new(12, Scope.new(permitted)), workspace: workspace, tickets: tickets, emails: emails,
      input: { 'view' => 'all' }.merge(input)).list
  end

  def test_channel_applies_before_paging_and_counts_within_both_read_scopes
    workspace = Workspace.new(items: [group(GROUPS.first, at(6))])
    filter = { 'channel' => 'CHAT_2', 'limit' => 1 }
    first = channel_page(filter, workspace: workspace)
    assert_equal [['3', 'CHAT_2', 'other', nil]], first[:items].map { |item| item.values_at(:id, :channel, :kind, :connection_id) }
    assert_equal({ 'waiting' => 1, 'mine' => 1, 'all' => 2 }, first[:counts])
    assert_equal 0, workspace.requests.fetch(0)[:limit]
    refute workspace.requests.fetch(0).key?(:owned)
    refute_nil first[:next_cursor]
    second = channel_page(filter.merge('cursor' => first[:next_cursor]))
    assert_equal [['1', 'CHAT_2']], second[:items].map { |item| item.values_at(:id, :channel) }
    assert_equal first[:counts], second[:counts]
    assert_nil second[:next_cursor]
    assert_empty channel_page(filter.merge('team_id' => '7'))[:items]
    assert_empty channel_page(filter.merge('kind' => 'private'))[:items]
    assert_empty channel_page(filter.merge('kind' => 'group'))[:items]
    assert_empty channel_page({ 'channel' => 'A' * 64 })[:items]
  end

  def test_channel_preserves_native_email_and_whatsapp_kind_filters
    whatsapp = channel_page({ 'channel' => 'WHATSAPP' })
    assert_equal [GROUPS.first, '2', '8'], whatsapp[:items].map { |item| item[:id] }
    assert_equal 3, whatsapp[:counts]['all']
    assert_equal ['2'], channel_page({ 'channel' => 'WHATSAPP', 'kind' => 'private' })[:items].map { |item| item[:id] }
    assert_equal [GROUPS.first], channel_page({ 'channel' => 'WHATSAPP', 'kind' => 'group' })[:items].map { |item| item[:id] }
    email = channel_page({ 'channel' => 'EMAIL' })
    assert_equal [%w[5 other EMAIL], %w[4 email EMAIL]], email[:items].map { |item| item.values_at(:id, :kind, :channel) }
    assert_equal 2, email[:counts]['all']
    assert_equal ['4'], channel_page({ 'channel' => 'EMAIL', 'kind' => 'email' })[:items].map { |item| item[:id] }
    assert_empty channel_page({ 'channel' => 'CHAT_2', 'kind' => 'email' })[:items]
  end

  def test_unknown_or_invalid_stored_channels_never_leak_or_fall_back_to_another_channel
    tickets = { 1 => [ticket(1), at(1)], 2 => [ticket(2, **direct, wasalx_channel: 'bad value'), at(2)] }
    items = list(tickets: tickets, emails: [2]).list[:items]
    assert_equal %w[other other], items.map { |item| item[:kind] }
    items.each { |item| refute item.key?(:channel) }
  end

  def test_channel_does_not_bypass_group_authorization
    workspace = Workspace.new(error: Wasalx::Client::PermanentRequestFailed.new('synthetic', http_status: 403))
    error = assert_raises(Wasalx::Client::PermanentRequestFailed) { channel_page({ 'channel' => 'CHAT_2' }, workspace: workspace) }
    assert_equal 403, error.http_status
  end

  def test_invalid_channel_is_rejected_before_any_query
    workspace = Workspace.new
    [nil, false, 1, [], {}, '', ' chat', 'chat', '1A', '_A', 'A-B', "A\n", "X' OR 1=1", 'A' * 65].each do |channel|
      assert_raises(ArgumentError) { list({ 'channel' => channel }, workspace: workspace).list }
    end
    assert_empty workspace.requests
  end

  def test_unowned_and_closed_cases_do_not_claim_an_owner_or_a_waiting_customer
    closed = ticket(1, state: State.new('closed', Named.new('closed')), **direct, wasalx_bot_state: 'BOT')
    item = list({ 'closed' => true }, tickets: { 1 => [closed, at(1)] }, waits: { 1 => { since: at(1), count: 2 } }).list[:items].first
    assert_equal [true, nil, 0, false, nil, nil], item.values_at(:closed, :waiting_since, :unread, :bot, :owner, :owner_id)
  end

  def test_bot_state_uses_the_existing_handover_attributes
    subject = list
    { ['BOT', nil] => true, ['ACTION_PENDING', nil] => true, ['BOT', 'true'] => false, ['HANDOFF_PENDING', nil] => false, ['HUMAN', nil] => false, [nil, nil] => false }.each do |(state, keep), expected|
      assert_equal expected, subject.bot?(ticket(1, wasalx_bot_state: state, wasalx_bot_keep_open: keep)), [state, keep].inspect
    end
  end

  def test_group_filters_follow_the_request_and_groups_leave_tag_closed_and_other_kind_lists
    workspace = Workspace.new(items: [group(GROUPS[0], at(1))])
    list({ 'view' => 'waiting', 'unassigned' => true, 'team_id' => '7', 'connection_id' => CONNECTION, 'query' => ' Branch ' }, workspace: workspace).list
    assert_equal({ limit: 51, view: 'WAITING', unassigned: true, team_id: '7', connection_id: CONNECTION, query: 'Branch', owned: [],
      order: 'LONGEST_WAIT' }, workspace.requests.last)
    [{ 'tag' => 'VIP' }, { 'kind' => 'private' }, { 'kind' => 'email' }].each do |input|
      page = list(input, workspace: workspace).list
      assert_equal 0, workspace.requests.last[:limit]
      assert_empty page[:items]
      assert_equal 1, page[:counts]['all']
    end
    page = list({ 'closed' => true }, workspace: workspace).list
    assert_empty page[:items]
    assert_equal 2, page[:counts]['all'], 'counts stay about open conversations'
    page = list({ 'kind' => 'group' }, workspace: workspace, tickets: { 1 => [ticket(1), at(2)] }).list
    assert_equal [GROUPS[0]], page[:items].map { |item| item[:id] }
    assert_equal({ 'waiting' => 1, 'mine' => 0, 'all' => 1 }, page[:counts])
  end

  def test_counts_are_capped
    page = list(workspace: Workspace.new(items: [group(GROUPS[0], at(1))]), counts: { 'waiting' => 1000, 'mine' => 0, 'all' => 1000 }).list
    assert_equal [1000, 0, 1000], page[:counts].values
  end

  def test_unknown_or_malformed_input_is_rejected_before_any_query
    workspace = Workspace.new
    cursor = ->(value) { Base64.urlsafe_encode64(JSON.generate(value), padding: false) }
    [{ 'actor' => '1' }, { 'view' => nil }, { 'view' => 'team' }, { 'kind' => 'other' }, { 'closed' => 'true' }, { 'unassigned' => 1 }, { 'limit' => 0 }, { 'limit' => 101 },
     { 'limit' => '5' }, { 'team_id' => 7 }, { 'team_id' => '07' }, { 'connection_id' => 'x' }, { 'query' => 'x' * 161 }, { 'query' => "a\nb" }, { 'tag' => ['VIP'] },
     { 'cursor' => '!' }, { 'cursor' => 5 }, { 'cursor' => cursor.call([at(1), 'user', '1']) }, { 'cursor' => cursor.call([at(1), 'ticket', "1' OR 1=1"]) },
     { 'cursor' => cursor.call([at(1), 'group', '1']) }, { 'cursor' => cursor.call(['2026-99-01T10:00:00.000000Z', 'ticket', '1']) }, { 'cursor' => cursor.call({}) },
     { 'cursor' => cursor.call(5) },
     { 'view' => 'waiting', 'cursor' => cursor.call(['waiting']) }, { 'view' => 'waiting', 'cursor' => cursor.call(['waiting', at(1), 'user', '1']) },
     { 'cursor' => cursor.call(['waiting', at(1), 'ticket', '1']) }].each do |input|
      assert_raises(ArgumentError, input.inspect) { list(input, workspace: workspace).list }
    end
    assert_empty workspace.requests
  end

  def test_group_authority_failure_is_not_shown_as_an_empty_inbox
    error = Wasalx::Client::TemporaryRequestFailed.new('synthetic')
    assert_raises(Wasalx::Client::TemporaryRequestFailed) { list(workspace: Workspace.new(error: error), tickets: { 1 => [ticket(1), at(1)] }).list }
  end

  def test_preview_is_one_bounded_line_of_whole_characters
    subject = list
    assert_equal 'One two', subject.send(:preview_text, " One\r\n\ttwo ")
    assert_nil subject.send(:preview_text, " \n")
    long = subject.send(:preview_text, '👩‍💻' * 100)
    assert_operator long.length, :<=, 160
    assert_equal ['👩‍💻'], long.delete_suffix('…').grapheme_clusters.uniq
  end

  def with_client(result)
    original = Wasalx::Client.method(:get)
    calls = []
    Wasalx::Client.define_singleton_method(:get) do |path, scope:, actor: nil|
      calls << [path, scope]
      raise result if result.is_a?(Exception)
      result
    end
    yield calls
  ensure
    Wasalx::Client.define_singleton_method(:get, original)
  end

  def test_detail_reuses_the_control_reply_window_and_survives_its_outage
    customer = Person.new(id: 9, fullname: 'Synthetic', mobile: '', phone: '+12025550123', email: 'customer@example.test')
    native = ticket(1, **direct, customer: customer)
    context = { 'connection_id' => CONNECTION, 'connection_name' => 'Main line', 'service_window_expires_at' => '2026-12-02T10:00:00.000Z' }
    with_client(context) do |calls|
      detail = list(waits: { 1 => { since: at(4), count: 1 } }).detail(native)
      assert_equal({ waiting_since: at(4), window_expires_at: '2026-12-02T10:00:00.000Z', connection_id: CONNECTION, connection_name: 'Main line', bot: false,
        tags: ['VIP'], customer_phone: '+12025550123', customer_email: 'customer@example.test' }, detail)
      assert_equal [['/internal/v1/zammad/tickets/1/context', 'zammad:context']], calls
      list.detail(ticket(2))
      assert_equal 1, calls.length, 'an email case has no WhatsApp context'
    end
    [context.merge('connection_id' => GROUPS[0]), Wasalx::Client::TemporaryRequestFailed.new('synthetic')].each do |result|
      with_client(result) do
        assert_equal [nil, nil, CONNECTION], list.detail(native).values_at(:window_expires_at, :connection_name, :connection_id)
      end
    end
  end

  def test_message_state_prefers_the_control_projection_and_never_presents_a_stale_state
    agent, customer = Named.new('Agent'), Named.new('Customer')
    article = ->(id, preferences = {}, **attributes) { Article.new(**{ id: id, internal: false, sender: agent, preferences: preferences, outbound: true }.merge(attributes)) }
    articles = [article.call(1, { 'wasalx_delivery_state' => 'QUEUED', 'wasalx_delivery_id' => 'x' }), article.call(2, { 'wasalx_delivery_state' => 'FAILED_TERMINAL' }),
      article.call(3), article.call(4, {}, outbound: false), article.call(5, {}, sender: customer), article.call(6, {}, internal: true),
      article.call(7, { 'wasalx_delivery_id' => 'x' })]
    native = ticket(1, **direct)
    with_client({ 'items' => [{ 'article_id' => '1', 'state' => 'READ' }] }) do |calls|
      assert_equal({ '1' => 'READ', '2' => 'FAILED', '3' => 'QUEUED', '4' => nil, '7' => 'UNKNOWN' }, list.delivery_states(native, articles))
      assert_equal [['/internal/v1/zammad/tickets/1/deliveries?article_ids=1%2C2%2C3%2C4%2C7', 'zammad:context']], calls
      assert_empty list.delivery_states(ticket(1), articles)
      assert_empty list.delivery_states(native, [articles[4]])
      assert_equal 1, calls.length
    end
    with_client(Wasalx::Client::TemporaryRequestFailed.new('synthetic')) do
      assert_equal({ '1' => 'UNKNOWN', '2' => 'FAILED', '3' => 'UNKNOWN', '4' => nil, '7' => 'UNKNOWN' }, list.delivery_states(native, articles))
    end
  end

  def test_all_list_queries_share_one_time_budget
    now = 0
    statements = []
    database = Module.new do
      define_singleton_method(:transaction) { |&block| block.call }
      define_singleton_method(:connection) { self }
      define_singleton_method(:execute) { |sql| statements << sql }
    end
    subject = Wasalx::PortalConversations.new(actor: Person.new(id: 12), input: { 'view' => 'all' })
    relation = Object.new
    relation.define_singleton_method(:limit) { |_count| self }
    # Each count takes five seconds, so the third one may not start.
    relation.define_singleton_method(:count) { (now += 5000) && 1 }
    subject.define_singleton_method(:monotonic_ms) { now }
    subject.define_singleton_method(:filtered) { |closed:| relation }
    subject.define_singleton_method(:view) { |scope, _name| scope }
    ActiveRecord.const_set(:Base, database)
    assert_raises(Wasalx::Client::TemporaryRequestFailed) { subject.send(:bounded) { subject.send(:ticket_counts_page) } }
    assert_equal [8000, 8000, 3000].map { |left| "SET LOCAL statement_timeout = #{left}" }, statements
    assert_equal 10_000, now
  ensure
    ActiveRecord.send(:remove_const, :Base)
  end
end
