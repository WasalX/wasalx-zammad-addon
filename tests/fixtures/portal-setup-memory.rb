# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
# In-memory stand-ins for the native models that the portal setup contract touches.
require 'time'

class Object
  def present?; respond_to?(:empty?) ? !empty? : !!self; end
end

module Enumerable
  def index_by; to_h { |row| [yield(row), row] }; end
end

module ActiveRecord
  class RecordNotFound < StandardError; end

  class Base
    class << self
      def sanitize_sql_like(value); value.gsub(/[\\%_]/) { "\\#{_1}" }; end
      def locks; @@locks ||= []; end
      def connection; Struct.new(:locks) { def execute(sql); locks << sql; end }.new(Base.locks); end
    end
  end
end

class MemoryRelation
  include Enumerable
  attr_reader :rows

  def initialize(rows); @rows = rows; end
  def with(rows); self.class.new(rows); end
  def each(&block); rows.each(&block); end
  def all; self; end
  def lock(*); self; end
  def order(*); with(rows.sort_by(&:id)); end
  alias reorder order
  def left_outer_joins(*); self; end
  def includes(*names); rows.each { |row| row.preloaded = names }; self; end
  def limit(count); with(rows.first(count)); end
  def select(name); rows.map(&name); end
  def pluck(*names); rows.map { |row| names.one? ? row.public_send(names.first) : names.map { |name| row.public_send(name) } }; end
  def pick(name); pluck(name).first; end
  def exists?; rows.any?; end
  def not(id:); with(rows.reject { |row| row.id == id }); end
  def find(id); rows.find { |row| row.id == id } || raise(ActiveRecord::RecordNotFound); end
  def delete_all; rows.each(&:destroy!); end
  def group(name); rows.group_by(&name).transform_values(&:length).then { |counts| Struct.new(:count).new(counts) }; end

  def where(condition = nil, *binds, **hash)
    return self if condition.nil? && hash.empty?
    return with(rows.select { |row| hash.all? { |key, value| match?(row, key, value) } }) if condition.nil?
    case condition
    when 'id > ?' then with(rows.select { |row| row.id > binds.first })
    when 'LOWER(name) = LOWER(?)' then with(rows.select { |row| row.name.downcase == binds.first.downcase })
    when 'text_modules.name ILIKE :q OR text_modules.keywords ILIKE :q'
      # The contract queries contain no wildcards; compare the escaped literal.
      text = hash.fetch(:q)[1..-2].gsub(/\\(.)/, '\1').downcase
      with(rows.select { |row| [row.name, row.keywords].any? { |value| value.to_s.downcase.include?(text) } })
    else raise "Unsupported query: #{condition}"
    end
  end

  private

  def match?(row, key, value)
    return value.fetch(:id).then { |ids| row.group_ids.empty? ? ids.include?(nil) : row.group_ids.any? { |id| ids.include?(id) } } if key == :groups
    value.is_a?(Array) ? value.include?(row.public_send(key)) : row.public_send(key) == value
  end
end

class MemoryRecord
  class << self
    %i[where lock order count pluck left_outer_joins includes all find].each do |name|
      define_method(name) { |*args, **options, &block| relation.public_send(name, *args, **options, &block) }
    end
    def columns(*names, **defaults)
      @columns = [:id, :created_at, :updated_at, *names, *defaults.keys]
      @defaults = defaults
      attr_accessor(*(@columns - [:result]))
    end
    attr_reader :defaults
    def store; @store ||= []; end
    def store=(rows); @store = rows; end
    def relation; MemoryRelation.new(store.dup); end
    def find_by(**values); where(**values).first; end
    def create!(values = {}); new(values).tap(&:save!); end
    def models; [WasalxAdminOperation, WasalxTicketOperation, WasalxConversationField, WasalxConversationFieldValue,
      WasalxSavedReplyLanguage, TextModule, Group, Ticket, Tag, Tag::Item, Tag::Object]; end
    def snapshot; models.to_h { |model| [model, model.store.map(&:dup)] }; end
    def restore(rows); rows.each { |model, values| model.store = values }; end
  end

  def initialize(values = {}); assign_attributes(self.class.defaults.transform_values(&:dup).merge(values)); end
  def assign_attributes(values); values.each { |key, value| public_send("#{key}=", value) }; end
  def persisted?; !id.nil?; end
  def update!(values); assign_attributes(values); save!; end
  def destroy!; self.class.store.delete_if { |row| row.id == id }; self; end
  def reload; self.class.find(id); end
  def lock!; self; end

  def save!
    @@clock = (defined?(@@clock) ? @@clock : Time.at(1_792_000_000).utc) + 1
    self.created_at ||= @@clock
    self.updated_at = @@clock
    unless persisted?
      @@id = (defined?(@@id) ? @@id : 0) + 1
      self.id = @@id
      self.class.store << self
    end
    self
  end
end

class MemoryReceipt < MemoryRecord
  attr_reader :result
  def result=(value); @result = JSON.parse(JSON.generate(value)); end
end

class WasalxAdminOperation < MemoryReceipt
  columns :operation_id, :portal_user_id, :native_user_id, :kind, :target_id, :request_sha256, :result
end

class WasalxTicketOperation < MemoryReceipt
  columns :operation_id, :portal_user_id, :native_user_id, :kind, :ticket_id, :request_sha256, :result
end

class WasalxConversationField < MemoryRecord
  columns :name, :kind, :created_by_id, :updated_by_id, choices: [], required: false, active: true
  def destroy!; WasalxConversationFieldValue.where(field_id: id).delete_all; super; end
end

class WasalxConversationFieldValue < MemoryRecord
  columns :ticket_id, :field_id, :value, :updated_by_id
end

class WasalxSavedReplyLanguage < MemoryRecord
  columns :text_module_id, :language
end

class TextModule < MemoryRecord
  columns :name, :keywords, :content, :created_by_id, :updated_by_id, active: true, group_ids: []
  attr_writer :preloaded
  class << self; attr_accessor :group_queries; end
  # Like Active Record, every read of the team IDs is one query unless the teams were preloaded.
  def group_ids
    self.class.group_queries = self.class.group_queries.to_i + 1 unless @preloaded&.include?(:groups)
    @group_ids
  end
  def destroy!; WasalxSavedReplyLanguage.where(text_module_id: id).delete_all; super; end
end

class Group < MemoryRecord
  columns :name
end

class Tag < MemoryRecord
  columns :tag_item_id, :tag_object_id, :o_id, :created_by_id

  class Object < MemoryRecord
    columns :name
  end

  class Item < MemoryRecord
    columns :name
    def name_downcase; name.downcase; end

    def self.rename(id:, name:, updated_by_id:)
      raise 'updated_by_id is required' unless updated_by_id
      find(id).update!(name: name)
    end

    def self.remove(id)
      Tag.where(tag_item_id: id).delete_all
      find(id).destroy!
    end
  end
end

class Ticket < MemoryRecord
  columns :title
  def tag_list; Tag.where(o_id: id).order(:id).map { |tag| Tag::Item.find(tag.tag_item_id).name }; end

  def tag_update(names, user_id)
    object = Tag::Object.find_by(name: 'Ticket') || Tag::Object.create!(name: 'Ticket')
    Tag.where(o_id: id).delete_all
    names.each { |name| Tag.create!(tag_item_id: Tag::Item.find_by(name: name).id, tag_object_id: object.id, o_id: id, created_by_id: user_id) }
    save!
  end
end

module Transaction
  def self.execute
    rows = MemoryRecord.snapshot
    yield
  rescue StandardError
    MemoryRecord.restore(rows)
    raise
  end
end

module ActionController
  class Base
    def self.helpers
      Module.new { def self.strip_tags(value); value.scan(/<[^>]*>|([^<]+)/).join; end }
    end
  end
end
