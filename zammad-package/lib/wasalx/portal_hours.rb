# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require_relative 'portal_setup_operation'
require_relative 'portal_setup_receipts'
require 'date'

module Wasalx
  # Working hours are native Calendars; nothing is copied into package tables.
  class PortalHours
    include PortalSetupOperation
    HOURS_WRITES = %w[HOURS_CREATE HOURS_SAVE HOURS_DELETE].freeze
    PERMISSION = 'admin.calendar'.freeze
    PortalSetupReceipts.register(HOURS_WRITES, permission: PERMISSION)
    # Reply targets and working hours reference each other, so their writes take one lock.
    LOCK = 'portal-hours-and-targets'.freeze
    DAYS = %w[mon tue wed thu fri sat sun].freeze
    TIME = /\A(?:[01][0-9]|2[0-3]):[0-5][0-9]\z/
    MAX_RANGES = 10 # Native business_hours is a 3000 character column.
    MAX_HOLIDAYS = 500

    def call
      case @kind
      when 'HOURS_LIST' then list
      when *HOURS_WRITES then mutate
      else raise ArgumentError
      end
    end

    private

    def list
      authorize!
      keys!(%w[cursor limit])
      rows, next_cursor = page(Calendar)
      used = usage
      { items: rows.map { |calendar| summary(calendar, used) }, next_cursor: next_cursor,
        timezones: Calendar.timezones.keys.sort, can_manage: @actor.permissions?(PERMISSION) }
    end

    def summary(calendar, used)
      days = read_days(calendar.business_hours)
      { id: calendar.id.to_s, name: calendar.name, timezone: calendar.timezone, default: calendar.default == true,
        days: days || DAYS.to_h { |day| [day, { active: false, ranges: [] }] },
        holidays: active_holidays(calendar).map { |date, meta| { date: date, name: holiday_name(meta) } },
        used_by: used.fetch(calendar.id, 0), editable: !days.nil?, version: version(calendar) }
    end

    def version(calendar)
      # Content, not updated_at: the nightly holiday feed touches rows without changing them.
      digest_version([calendar.id, calendar.name, calendar.timezone, calendar.default, calendar.business_hours.to_h, calendar.public_holidays.to_h])
    end

    def read_days(value)
      stored = value.to_h.transform_keys(&:to_s)
      return if (stored.keys - DAYS).any?
      DAYS.to_h do |day|
        meta = (stored[day] || {}).to_h.transform_keys(&:to_s)
        ranges = meta['timeframes'] || []
        return nil unless valid_ranges?(ranges)
        [day, { active: [true, 'true'].include?(meta['active']), ranges: ranges.sort }]
      end
    end

    def valid_ranges?(ranges)
      return false unless ranges.is_a?(Array) && ranges.all? { |range| range.is_a?(Array) && range.length == 2 && range.all? { |time| time.is_a?(String) && TIME.match?(time) } && range[0] < range[1] }
      ranges.sort.each_cons(2).all? { |first, second| first[1] <= second[0] }
    end

    def days!(value)
      raise ArgumentError unless value.is_a?(Hash) && value.keys.sort == DAYS.sort
      days = DAYS.to_h do |day|
        meta = value[day]
        raise ArgumentError unless meta.is_a?(Hash) && meta.keys.sort == %w[active ranges] && [true, false].include?(meta['active']) && meta['ranges'].is_a?(Array) && meta['ranges'].length <= MAX_RANGES
        # Native calendars write the end of the day as 23:59.
        ranges = meta['ranges'].map { |range| range.is_a?(Array) && range[1] == '24:00' ? [range[0], '23:59'] : range }
        raise ArgumentError unless valid_ranges?(ranges) && (!meta['active'] || ranges.any?)
        [day, { 'active' => meta['active'], 'timeframes' => ranges.sort }]
      end
      raise ArgumentError unless days.values.any? { |meta| meta['active'] }
      days.with_indifferent_access
    end

    def active_holidays(calendar)
      calendar.public_holidays.to_h.select { |_date, meta| meta && [true, 'true'].include?(meta['active']) && !meta['removed'] }.sort
    end

    def holiday_name(meta)
      meta['summary'].to_s.gsub(/[[:cntrl:]]/, ' ').strip[0, 160]
    end

    def holidays!(value, calendar)
      raise ArgumentError unless value.is_a?(Array) && value.length <= MAX_HOLIDAYS
      wanted = value.to_h do |item|
        raise ArgumentError unless item.is_a?(Hash) && item.keys.sort == %w[date name]
        [date!(item['date']), text!(item['name'], 160, blank: true)]
      end
      raise ArgumentError unless wanted.length == value.length
      stored = calendar ? calendar.public_holidays.to_h.transform_values { |meta| meta.to_h.transform_keys(&:to_s) } : {}
      # A date that came from a subscribed feed is switched off, not removed: the feed would add it again.
      stored = stored.each_with_object({}) do |(date, meta), result|
        next if wanted.key?(date)
        active = [true, 'true'].include?(meta['active']) && !meta['removed']
        next if active && !meta['feed']
        result[date] = meta.merge('active' => false)
      end.merge(wanted.to_h do |date, name|
        meta = (stored[date] || {}).except('removed')
        [date, meta.merge('active' => true, 'summary' => stored[date] && holiday_name(meta) == name ? meta['summary'] : name)]
      end)
      stored.sort.to_h.with_indifferent_access
    end

    def date!(value)
      raise ArgumentError unless value.is_a?(String) && value.match?(/\A[12][0-9]{3}-[0-9]{2}-[0-9]{2}\z/)
      Date.iso8601(value)
      value
    end

    def usage
      counts = Sla.group(:calendar_id).count
      [Trigger, Job].each do |model|
        model.find_each { |row| references(row.condition).uniq.each { |id| counts[id] = counts.fetch(id, 0) + 1 } }
      end
      counts
    end

    # Triggers and schedulers can ask whether a calendar is in working time, at any nesting depth.
    def references(node)
      case node
      when Hash
        node.flat_map do |key, value|
          own = key.to_s == 'execution_time.calendar_id' && value.is_a?(Hash) ? Array(value['value'] || value[:value]) : []
          own += Array(node['value'] || node[:value]) if key.to_s == 'name' && value == 'execution_time.calendar_id'
          own.map(&:to_i) + references(value)
        end
      when Array then node.flat_map { |value| references(value) }
      else []
      end
    end

    def mutate
      case @kind
      when 'HOURS_CREATE' then exact_keys!(%w[operation_id name timezone days holidays], %w[default])
      when 'HOURS_SAVE' then exact_keys!(%w[operation_id hours_id expected_version name timezone days holidays], %w[default])
      else exact_keys!(%w[operation_id hours_id expected_version])
      end
      hours_id = @kind == 'HOURS_CREATE' ? nil : id!(@input['hours_id']).to_s
      apply!(hours_id, permission: PERMISSION) do
        lock!(LOCK)
        calendar = hours_id && Calendar.lock.find(hours_id)
        raise Conflict if calendar && @input['expected_version'] != version(calendar)
        if @kind == 'HOURS_DELETE'
          raise Conflict if calendar.default || usage.fetch(calendar.id, 0).positive?
          calendar.destroy!
        else
          calendar = write(calendar)
        end
        { hours_id: calendar.id.to_s }
      end
    end

    def write(calendar)
      raise Conflict if calendar && read_days(calendar.business_hours).nil?
      timezone = @input['timezone']
      raise ArgumentError unless timezone.is_a?(String) && Calendar.timezones.key?(timezone)
      attributes = { name: text!(@input['name'], 160), timezone: timezone, business_hours: days!(@input['days']),
        public_holidays: holidays!(@input['holidays'], calendar), updated_by_id: @actor.id }
      if @input.key?('default')
        # One calendar is always the default: it is replaced by choosing another, never switched off.
        raise ArgumentError unless [true, false].include?(@input['default']) && !(calendar&.default && !@input['default'])
        attributes[:default] = @input['default']
      end
      calendar ||= Calendar.new(created_by_id: @actor.id)
      calendar.assign_attributes(attributes)
      calendar.save!
      calendar
    end
  end
end
