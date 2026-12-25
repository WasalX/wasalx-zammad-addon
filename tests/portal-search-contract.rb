# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require 'minitest/autorun'
class Object
  def blank? = respond_to?(:empty?) ? !!empty? : !self
  def present? = !blank?
  def presence = present? ? self : nil
end
require_relative '../zammad-package/lib/wasalx/client'
require_relative '../zammad-package/lib/wasalx/portal_search'

class PortalSearchContract < Minitest::Test
  GROUP = '13000000-0000-4000-8000-000000000009'.freeze
  MESSAGE = '14000000-0000-4000-8000-000000000001'.freeze
  Actor = Struct.new(:id)

  class Workspace
    attr_reader :requests
    def initialize(items: [], files: [])
      @items, @files, @requests = items, files, []
    end

    def search(request)
      @requests << request
      { 'items' => @items, 'files' => @files, 'covered' => [{ 'connection_id' => 'line', 'external_group_id' => 'chat' }] }
    end
  end

  # Only the native queries are replaced; validation, merging, limits and snippets are the shipped code.
  class Search < Wasalx::PortalSearch
    def initialize(rows: {}, **options)
      super(**options)
      @rows = rows
    end

    private

    def bounded = yield
    def conversation_rows = @rows.fetch(:conversations, [])
    def case_rows = @rows.fetch(:cases, [])
    def file_rows = @rows.fetch(:files, [])
  end

  def at(second) = format('2026-12-01T10:00:%02d.000000Z', second)
  def search(input = {}, **rows) = Search.new(actor: Actor.new(12), input: { 'query' => '1234567890' }.merge(input), rows: rows)
  def conversation(id, second) = { kind: 'private', id: id.to_s, at: at(second) }
  def group(second, **attributes)
    { 'id' => GROUP, 'name' => 'Branches', 'message_id' => MESSAGE, 'author' => 'Yasir', 'text' => 'Request 1234567890 is late', 'at' => at(second) }
      .merge(attributes.transform_keys(&:to_s))
  end

  def test_groups_and_cases_share_one_newest_first_order_and_one_limit
    workspace = Workspace.new(items: [group(3)], files: [{ 'id' => GROUP, 'name' => 'Branches', 'message_id' => MESSAGE, 'filename' => 'a.pdf', 'at' => at(1) }])
    subject = search({ 'limit' => 2 }, conversations: [conversation(1, 5), conversation(2, 1)], cases: [{ ticket_number: '1001' }])
    result = subject.call(workspace)
    assert_equal ['1', GROUP], result['conversations'].map { |row| row[:id] }
    assert_equal({ kind: 'group', id: GROUP, ticket_number: nil, name: 'Branches', text: 'Yasir: Request 1234567890 is late', message_id: MESSAGE, at: at(3) },
      result['conversations'].last)
    assert_equal [{ filename: 'a.pdf', kind: 'group', id: GROUP, ticket_number: nil, message_id: MESSAGE, name: 'Branches', at: at(1) }], result['files']
    assert_equal({ 'conversations' => true, 'cases' => false, 'files' => false }, result['more'])
  end

  def test_filters_reach_the_group_search_and_a_tag_leaves_groups_out
    workspace = Workspace.new(items: [group(1)])
    subject = search({ 'type' => 'files', 'team_id' => '7', 'days' => 30, 'query' => ' late ' })
    subject.call(workspace)
    request = workspace.requests.last
    assert_match(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z\z/, request.delete(:since))
    assert_equal({ query: 'late', limit: 6, conversations: false, files: true, team_id: '7' }, request)
    assert_empty search({ 'tag' => 'VIP' }).call(workspace)['conversations']
    assert_equal 1, workspace.requests.length
  end

  def test_a_long_message_shows_the_words_around_the_match
    text = "#{'early words ' * 40}reference 1234567890 arrived #{'later words ' * 40}"
    snippet = search.send(:snippet, text)
    assert_operator snippet.length, :<=, 160
    assert_includes snippet, 'reference 1234567890 arrived'
    assert snippet.start_with?('…') && snippet.end_with?('…')
    assert_nil search.send(:snippet, nil)
  end

  def test_unknown_or_malformed_input_is_rejected_before_any_query
    workspace = Workspace.new
    [{ 'actor' => '1' }, { 'query' => nil }, { 'query' => 'a' }, { 'query' => ' a ' }, { 'query' => 5 }, { 'query' => 'x' * 161 }, { 'query' => "ab\nc" }, { 'type' => 'people' },
     { 'days' => 31 }, { 'days' => '30' }, { 'limit' => 0 }, { 'limit' => 101 }, { 'limit' => '5' }, { 'team_id' => 7 }, { 'team_id' => '07' }, { 'tag' => ['VIP'] }].each do |input|
      assert_raises(ArgumentError, input.inspect) { search(input).call(workspace) }
    end
    assert_empty workspace.requests
  end
end
