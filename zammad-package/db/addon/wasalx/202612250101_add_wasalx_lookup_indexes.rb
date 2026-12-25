# SPDX-License-Identifier: AGPL-3.0-only
class AddWasalxLookupIndexes
  # Copyright (c) 2026 WasalX
  # The conversation list reads the latest public message of every matching ticket, and
  # customer lookups compare lower-case addresses. Neither has a native index.
  LAST_MESSAGE = 'index_wasalx_articles_last_public_message'.freeze
  CUSTOMER_EMAIL = 'index_wasalx_users_lower_email'.freeze

  def self.up
    add(LAST_MESSAGE, :ticket_articles, %i[ticket_id id], order: { id: :desc }, include: %i[created_at sender_id], where: 'NOT internal')
    add(CUSTOMER_EMAIL, :users, 'lower(email)')
  end

  # Building concurrently keeps tickets and logins writable on a large installation.
  def self.add(name, table, columns, **options)
    connection = ActiveRecord::Base.connection
    valid = connection.select_value("SELECT indisvalid FROM pg_index WHERE indexrelid = to_regclass(#{connection.quote(name)})")
    return if valid == true

    options[:algorithm] = :concurrently unless connection.transaction_open?
    # An interrupted concurrent build leaves an unusable index under this name.
    connection.remove_index(table, name: name) if valid == false
    connection.add_index(table, columns, name: name, **options)
  end
  private_class_method :add

  def self.down
    connection = ActiveRecord::Base.connection
    connection.remove_index(:ticket_articles, name: LAST_MESSAGE, if_exists: true)
    connection.remove_index(:users, name: CUSTOMER_EMAIL, if_exists: true)
  end
end
