# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require 'minitest/autorun'
require 'digest'
require 'json'
require 'securerandom'
# A real Active Record environment can be loaded first; otherwise use the in-memory models.
require_relative 'fixtures/portal-setup-memory' unless defined?(ActiveRecord::Base)

module Exceptions
  class Forbidden < StandardError; end
end

class TicketPolicy
  class << self
    attr_accessor :readable, :writable
  end
  def initialize(actor, ticket); @actor, @ticket = actor, ticket; end
  def agent_read_access?; self.class.readable.include?(@ticket.id); end
  def agent_update_access?; self.class.writable.include?(@ticket.id); end
end

module Wasalx
  module ServiceIdentity
    def self.digest(value); Digest::SHA256.hexdigest(JSON.generate(value)); end
  end
end

require_relative '../zammad-package/lib/wasalx/portal_delegation'
require_relative '../zammad-package/lib/wasalx/portal_tags'
require_relative '../zammad-package/lib/wasalx/portal_fields'
require_relative '../zammad-package/lib/wasalx/portal_saved_replies'

class PortalSetupContractTest < Minitest::Test
  Actor = Struct.new(:id, :permissions, :teams) do
    def reload; self; end
    def permissions?(name); permissions.include?(name); end
    def permissions!(name); permissions?(name) || raise(Exceptions::Forbidden); end
    def group_ids_access(access); access == 'read' ? teams : []; end
  end
  Conflict = Wasalx::PortalTeamAdministration::Conflict
  Forbidden = Exceptions::Forbidden
  SETUP = %w[admin.tag admin.object admin.text_module].freeze
  MODELS = [WasalxAdminOperation, WasalxTicketOperation, WasalxConversationFieldValue, WasalxConversationField,
    WasalxSavedReplyLanguage, Tag, Tag::Item, Tag::Object, TextModule, Group, Ticket].freeze

  def setup
    ENV['WASALX_SERVICE_JWT_SECRET'] = 'synthetic-setup-secret'
    MODELS.each { |model| model.all.to_a.each(&:destroy!) }
    @support = Group.create!(name: 'Support')
    @billing = Group.create!(name: 'Billing')
    @admin = Actor.new(1, SETUP, [])
    @agent = Actor.new(2, [], [@support.id])
    @ticket = Ticket.create!(title: 'Synthetic')
    TicketPolicy.readable = TicketPolicy.writable = [@ticket.id]
  end

  def call(operation, input = {}, actor: @admin, fresh: actor, user: 'member-fixture')
    envelope = { 'operation' => operation, 'input' => JSON.parse(JSON.generate(input)), 'actor' => { 'user_id' => user } }
    handler = case operation
              when 'SETUP_RECEIPT' then Wasalx::PortalSetupReceipts
              when /TAG/ then Wasalx::PortalTags
              when /FIELD/ then Wasalx::PortalFields
              else Wasalx::PortalSavedReplies
              end
    JSON.parse(JSON.generate(handler.new(actor: actor, envelope: envelope, authorizer: -> { fresh }).call))
  end

  def write(operation, input = {}, **options)
    call(operation, { operation_id: SecureRandom.uuid }.merge(input), **options)
  end

  def row(operation, id, **options)
    call(operation, {}, **options).fetch('items').find { |item| item['id'] == id }
  end

  def field(**values)
    write('FIELD_CREATE', { name: 'Order', type: 'text', choices: [], required: false, active: true }.merge(values)).fetch('id')
  end

  def reply(**values)
    { name: 'Greeting', shortcut: 'hello', body: 'Hello {customer}', language: 'en', team_ids: [], active: true }.merge(values)
  end

  def test_setup_writes_apply_once_and_receipts_report_the_original_outcome
    input = { operation_id: SecureRandom.uuid, name: 'Urgent' }
    first = call('TAG_CREATE', input)
    assert_equal 'APPLIED', first['state']
    assert_equal first, call('TAG_CREATE', input)
    assert_equal 1, Tag::Item.count
    assert_equal first, call('SETUP_RECEIPT', { operation_id: input[:operation_id], kind: 'TAG_CREATE' })
    assert_raises(Conflict) { call('TAG_CREATE', input.merge(name: 'Changed')) }
    assert_raises(Conflict) { call('TAG_CREATE', input, user: 'other-member') }
    assert_raises(Conflict) { call('SETUP_RECEIPT', { operation_id: input[:operation_id], kind: 'FIELD_CREATE' }) }
    other = Actor.new(3, SETUP, [])
    assert_raises(Conflict) { call('SETUP_RECEIPT', { operation_id: input[:operation_id], kind: 'TAG_CREATE' }, actor: other) }
  end

  def test_missing_receipt_can_be_cancelled_and_fences_a_late_original
    operation = SecureRandom.uuid
    lookup = { operation_id: operation, kind: 'TAG_CREATE' }
    assert_equal({ 'state' => 'UNKNOWN' }, call('SETUP_RECEIPT', lookup))
    assert_equal 0, WasalxAdminOperation.count
    assert_equal({ 'state' => 'CANCELLED' }, call('SETUP_RECEIPT', lookup.merge(cancel_if_missing: true)))
    assert_equal({ 'state' => 'CANCELLED' }, call('SETUP_RECEIPT', lookup))
    assert_raises(Conflict) { call('TAG_CREATE', { operation_id: operation, name: 'Late' }) }
    assert_equal 0, Tag::Item.count
    [{ kind: 'REPLY' }, { kind: nil }, { cancel_if_missing: 'yes' }, { extra: 1 }, { operation_id: 'x' }].each do |bad|
      assert_raises(ArgumentError) { call('SETUP_RECEIPT', lookup.merge(bad)) }
    end
  end

  def test_receipt_registry_gates_every_registered_kind
    receipts = Wasalx::PortalSetupReceipts
    %w[TAG_CREATE TAG_SAVE TAG_DELETE FIELD_CREATE FIELD_SAVE FIELD_DELETE SAVED_REPLY_CREATE SAVED_REPLY_SAVE SAVED_REPLY_DELETE].each do |kind|
      assert receipts.privileged?(kind, {}), kind
      assert receipts.privileged?('SETUP_RECEIPT', { 'kind' => kind, 'cancel_if_missing' => true })
      refute receipts.privileged?('SETUP_RECEIPT', { 'kind' => kind })
      assert_raises(Forbidden) { write(kind, actor: @agent) }
      assert_raises(Forbidden) { call('SETUP_RECEIPT', { operation_id: SecureRandom.uuid, kind: kind, cancel_if_missing: true }, actor: @agent) }
      assert_includes Wasalx::PortalDelegation::OPERATIONS, kind
    end
    %w[TAG_LIST CONVERSATION_TAGS_SAVE CONVERSATION_FIELDS_SAVE SAVED_REPLY_LIST].each { |kind| refute receipts.privileged?(kind, {}) }
    # A role removed between admission and the write denies it; so does a changed account.
    assert_raises(Forbidden) { write('TAG_CREATE', { name: 'Race' }, fresh: Actor.new(1, [], [])) }
    assert_raises(Forbidden) { write('TAG_CREATE', { name: 'Race' }, fresh: Actor.new(9, SETUP, [])) }
    assert_equal 0, WasalxAdminOperation.count
    receipts.register(%w[EXAMPLE_SAVE], permission: 'admin.example', privileged: false)
    refute receipts.privileged?('EXAMPLE_SAVE', {})
  ensure
    receipts::KINDS.delete('EXAMPLE_SAVE')
  end

  def test_tags_are_versioned_unique_and_counted
    id = write('TAG_CREATE', { name: ' Urgent ' }).fetch('id')
    other = write('TAG_CREATE', { name: 'VIP' }).fetch('id')
    write('CONVERSATION_TAGS_SAVE', { ticket_id: @ticket.id.to_s, tags: ['Urgent'] }, actor: @agent)
    tag = row('TAG_LIST', id)
    assert_equal ['Urgent', 1], tag.values_at('name', 'used')
    assert_equal 0, row('TAG_LIST', other)['used']
    assert call('TAG_LIST')['can_manage']
    refute call('TAG_LIST', {}, actor: @agent)['can_manage']
    page = call('TAG_LIST', { limit: 1 })
    assert_equal id, page['next_cursor']
    assert_equal [other], call('TAG_LIST', { limit: 1, cursor: id })['items'].map { |item| item['id'] }

    assert_raises(Conflict) { write('TAG_CREATE', { name: 'urgent' }) }
    assert_raises(Conflict) { write('TAG_SAVE', { tag_id: id, expected_version: tag['version'], name: 'vip' }) }
    ['', 'a,b', 'a*', "a\nb", 'x' * 101, 5].each { |name| assert_raises(ArgumentError) { write('TAG_CREATE', { name: name }) } }
    write('TAG_SAVE', { tag_id: id, expected_version: tag['version'], name: 'URGENT' })
    assert_equal ['URGENT'], Ticket.find(@ticket.id).tag_list
    assert_raises(Conflict) { write('TAG_DELETE', { tag_id: id, expected_version: tag['version'] }) }
    write('TAG_DELETE', { tag_id: id, expected_version: row('TAG_LIST', id)['version'] })
    assert_empty Ticket.find(@ticket.id).tag_list
    assert_raises(ActiveRecord::RecordNotFound) { write('TAG_DELETE', { tag_id: id, expected_version: tag['version'] }) }
  end

  def test_conversation_tags_accept_only_existing_tags_and_need_write_access
    %w[One Two].each { |name| write('TAG_CREATE', { name: name }) }
    input = { operation_id: SecureRandom.uuid, ticket_id: @ticket.id.to_s, tags: %w[One Two] }
    result = call('CONVERSATION_TAGS_SAVE', input, actor: @agent)
    assert_equal ['APPLIED', %w[One Two]], result.values_at('state', 'tags')
    assert_equal Ticket.find(@ticket.id).updated_at.utc.iso8601(6), result['updated_at']
    assert_equal result, call('CONVERSATION_TAGS_SAVE', input, actor: @agent)
    assert_raises(Conflict) { call('CONVERSATION_TAGS_SAVE', input.merge(tags: []), actor: @agent) }
    receipt = WasalxTicketOperation.find_by(operation_id: input[:operation_id])
    assert_equal %w[operation_id state ticket_id], receipt.result.keys.sort
    [['Missing'], %w[One One], ['one'], 'One', [1]].each do |tags|
      assert_raises(ArgumentError) { write('CONVERSATION_TAGS_SAVE', { ticket_id: @ticket.id.to_s, tags: tags }, actor: @agent) }
    end
    assert_equal 2, Tag::Item.count
    TicketPolicy.writable = []
    assert_raises(Forbidden) { write('CONVERSATION_TAGS_SAVE', { ticket_id: @ticket.id.to_s, tags: [] }, actor: @agent) }
    assert_equal %w[One Two], Ticket.find(@ticket.id).tag_list
  end

  def test_field_definitions_validate_type_choices_and_version
    id = field(name: 'Plan', type: 'choice', choices: %w[Basic Pro])
    hidden = field(name: 'Old', active: false)
    current = row('FIELD_LIST', id)
    assert_equal ['Plan', 'choice', %w[Basic Pro], false, true], current.values_at('name', 'type', 'choices', 'required', 'active')
    assert_nil row('FIELD_LIST', hidden, actor: @agent)
    assert row('FIELD_LIST', hidden)
    assert_raises(Conflict) { field(name: 'plan') }
    [{ type: 'number' }, { type: 'choice' }, { choices: ['x'] }, { type: 'choice', choices: %w[a a] }, { required: 'no' }].each do |bad|
      assert_raises(ArgumentError) { field(name: 'Bad', **bad) }
    end
    save = { field_id: id, expected_version: current['version'], name: 'Plan', type: 'choice', choices: %w[Pro], required: true, active: true }
    write('CONVERSATION_FIELDS_SAVE', { ticket_id: @ticket.id.to_s, values: { id => 'Basic' } }, actor: @agent)
    assert_raises(Conflict) { write('FIELD_SAVE', save.merge(type: 'text', choices: [])) }
    write('FIELD_SAVE', save)
    assert_raises(Conflict) { write('FIELD_SAVE', save) }
    write('FIELD_DELETE', { field_id: id, expected_version: row('FIELD_LIST', id)['version'] })
    assert_equal 0, WasalxConversationFieldValue.count
  end

  def test_field_values_are_partial_validated_and_never_stored_in_receipts
    text = field(name: 'Order')
    choice = field(name: 'Plan', type: 'choice', choices: %w[Basic Pro], required: true)
    date = field(name: 'Due', type: 'date')
    save = ->(values, **options) { write('CONVERSATION_FIELDS_SAVE', { ticket_id: @ticket.id.to_s, values: values }, actor: @agent, **options) }
    show = -> { call('CONVERSATION_FIELDS_SHOW', { ticket_id: @ticket.id.to_s }, actor: @agent)['values'] }
    save.call({ text => 'A-1', choice => 'Pro', date => '2026-02-28' })
    save.call({ text => '' })
    assert_equal({ choice => 'Pro', date => '2026-02-28' }, show.call)
    refute_includes WasalxTicketOperation.all.map(&:result).to_s, 'A-1'
    [{ choice => 'Other' }, { choice => '' }, { date => '2026-02-30' }, { date => '28/02/2026' }, { text => 'x' * 501 }, { text => 1 },
     { '999999' => 'x' }, { 'name' => 'x' }, []].each { |values| assert_raises(ArgumentError) { save.call(values) } }
    assert_equal({ choice => 'Pro', date => '2026-02-28' }, show.call)
    assert_equal [{ name: 'Plan', value: 'Pro' }, { name: 'Due', value: '2026-02-28' }], Wasalx::PortalFields.export(@ticket.id)
    TicketPolicy.writable = []
    assert_raises(Forbidden) { save.call({ text => 'B' }) }
    TicketPolicy.readable = []
    assert_raises(Forbidden) { show.call }
  end

  def test_saved_replies_round_trip_and_keep_native_placeholders
    body = "Hello {customer}\nCase {case} <b> & \"quotes\"\n\n{agent}"
    id = write('SAVED_REPLY_CREATE', reply(body: body, team_ids: [@support.id.to_s])).fetch('id')
    current = row('SAVED_REPLY_LIST', id)
    assert_equal ['Greeting', 'hello', body, 'en', [@support.id.to_s], true], current.values_at('name', 'shortcut', 'body', 'language', 'team_ids', 'active')
    native = TextModule.find(id.to_i)
    assert_includes native.content, '#{ticket.customer.fullname}'
    refute_includes native.content, '<b>'

    native.update!(content: '<div>Dear #{ticket.customer.firstname} #{ticket.customer.lastname},</div><p><i>Thanks</i>&nbsp;#{user.firstname}</p>')
    current = row('SAVED_REPLY_LIST', id)
    assert_equal "Dear {customer},\nThanks {agent}", current['body']
    save = reply(reply_id: id, expected_version: current['version'], body: current['body'], shortcut: '', language: nil)
    write('SAVED_REPLY_SAVE', save)
    assert_includes TextModule.find(id.to_i).content, '<i>Thanks</i>'
    updated = row('SAVED_REPLY_LIST', id)
    assert_equal ['', nil, []], updated.values_at('shortcut', 'language', 'team_ids')
    assert_raises(Conflict) { write('SAVED_REPLY_SAVE', save) }
    [{ body: ' ' }, { body: 'x' * 4097 }, { language: 'fr' }, { team_ids: ['999999'] }, { team_ids: 'all' }, { active: nil }, { name: '' }, { note: 'x' }].each do |bad|
      assert_raises(ArgumentError) { write('SAVED_REPLY_CREATE', reply(**bad)) }
    end
    write('SAVED_REPLY_DELETE', { reply_id: id, expected_version: updated['version'] })
    assert_empty call('SAVED_REPLY_LIST')['items']
  end

  def test_saving_never_cuts_off_a_longer_native_text
    id = write('SAVED_REPLY_CREATE', reply).fetch('id')
    TextModule.find(id.to_i).update!(content: "<div>#{'x' * 5000}</div>")
    current = row('SAVED_REPLY_LIST', id)
    assert_equal 4096, current['body'].length
    save = reply(reply_id: id, expected_version: current['version'], name: 'Renamed', body: current['body'])
    assert_raises(ArgumentError) { write('SAVED_REPLY_SAVE', save.merge(body: 'Shorter')) }
    write('SAVED_REPLY_SAVE', save)
    assert_equal ['Renamed', 5000], [TextModule.find(id.to_i).name, TextModule.find(id.to_i).content.count('x')]
  end

  def test_saved_replies_are_limited_to_active_ones_for_the_members_teams
    write('SAVED_REPLY_CREATE', reply(name: 'Everyone'))
    write('SAVED_REPLY_CREATE', reply(name: 'Support', shortcut: '50%', team_ids: [@support.id.to_s]))
    write('SAVED_REPLY_CREATE', reply(name: 'Billing', team_ids: [@billing.id.to_s]))
    write('SAVED_REPLY_CREATE', reply(name: 'Paused', active: false))
    names = ->(input = {}, **options) { call('SAVED_REPLY_LIST', input, **options)['items'].map { |item| item['name'] } }
    assert_equal %w[Everyone Support Billing Paused], names.call
    assert_equal %w[Everyone Support], names.call(actor: @agent)
    assert_equal %w[Everyone Support], names.call({ team_id: @support.id.to_s }, actor: @agent)
    assert_equal %w[Support], names.call({ query: '50%' }, actor: @agent)
    assert_raises(Forbidden) { names.call({ team_id: @billing.id.to_s }, actor: @agent) }
    assert_equal %w[Everyone Billing], names.call({ team_id: @billing.id.to_s }, actor: Actor.new(1, SETUP, [@billing.id]))
  end

  def test_saved_reply_list_reads_the_teams_of_all_rows_at_once
    5.times { |index| write('SAVED_REPLY_CREATE', reply(name: "Reply #{index}", team_ids: [@support.id.to_s])) }
    TextModule.group_queries = 0
    assert_equal 5, call('SAVED_REPLY_LIST')['items'].length
    assert_equal 0, TextModule.group_queries
  end
end
