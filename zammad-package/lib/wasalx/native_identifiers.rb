# SPDX-License-Identifier: AGPL-3.0-only

# Copyright (c) 2026 WasalX
module Wasalx
  module NativeIdentifiers
    CATALOG_PAGE_LIMIT = 100

    private

    def present_param(value)
      return nil if value.nil? || (value.is_a?(String) && value.strip.empty?)

      value
    end

    def bounded_limit!(value, default: 50, maximum: 100, label: 'message')
      return default if present_param(value).nil?

      limit = if value.is_a?(Integer)
                value
              elsif value.is_a?(String) && value.match?(/\A[1-9][0-9]*\z/)
                Integer(value, 10)
              end
      raise ActionController::BadRequest, __("Invalid #{label} limit") if !limit || limit < 1 || limit > maximum

      limit
    end

    def paginate_by_id(relation, after_id: nil, limit: nil, default_limit: CATALOG_PAGE_LIMIT,
                       maximum_limit: CATALOG_PAGE_LIMIT, label: 'page')
      page_limit = bounded_limit!(limit, default: default_limit, maximum: maximum_limit, label: label)
      scope = relation.order(:id)
      unless present_param(after_id).nil?
        cursor = Integer(positive_identifier!(after_id, "#{label} cursor"), 10)
        scope = scope.where('id > ?', cursor)
      end
      rows = scope.limit(page_limit + 1).to_a
      last = rows[page_limit - 1]
      last_id = last.respond_to?(:id) ? last.id : last&.attributes&.fetch('id')
      [rows.first(page_limit), rows.length > page_limit ? last_id.to_s : nil]
    end

    def positive_identifier!(value, label)
      text = value.to_s
      raise ActionController::BadRequest, __("Invalid #{label} identifier") if !text.match?(/\A[1-9][0-9]{0,15}\z/)

      text
    end

    def uuid!(value, label)
      text = value.to_s
      pattern = /\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i
      raise ActionController::BadRequest, __("Invalid #{label} identifier") if !text.match?(pattern)

      text.downcase
    end

  end
end
