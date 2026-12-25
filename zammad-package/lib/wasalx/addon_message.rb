# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

module Wasalx
  # Zammad loads only its own POT for en-us, so read the add-on catalogue directly.
  module AddonMessage
    def self.translate(key)
      require 'poparser' unless defined?(PoParser)

      locale = Locale.default == 'ar' ? 'ar' : 'en-us'
      catalog = File.expand_path("../../i18n/wasalx.#{locale}.po", __dir__)
      message = PoParser.parse_file(catalog).entries.find { |entry| entry.msgid.to_s == key && entry.translated? }
      raise KeyError, "Missing #{locale} translation for #{key}" if !message

      message.msgstr.to_s
    end
  end
end
