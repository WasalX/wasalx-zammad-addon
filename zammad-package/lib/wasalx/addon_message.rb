# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

module Wasalx
  # Zammad loads only its own POT for en-us, so read the add-on catalogue directly.
  module AddonMessage
    def self.translate(key)
      locale = Locale.default == 'ar' ? 'ar' : 'en-us'
      message = lookup(key, locale: locale)
      raise KeyError, "Missing #{locale} translation for #{key}" if message.nil?

      message
    end

    def self.lookup(key, locale:)
      require 'poparser' unless defined?(PoParser)

      catalog_locale = locale == 'ar' ? 'ar' : 'en-us'
      catalog = File.expand_path("../../i18n/wasalx.#{catalog_locale}.po", __dir__)
      return nil unless File.file?(catalog)

      message = PoParser.parse_file(catalog).entries.find { |entry| entry.msgid.to_s == key && entry.translated? }
      message&.msgstr&.to_s
    end
  end
end
