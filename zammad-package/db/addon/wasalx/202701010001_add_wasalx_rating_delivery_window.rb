# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

class AddWasalxRatingDeliveryWindow
  def self.up
    return if ActiveRecord::Migration.column_exists?(:wasalx_rating_requests, :delivery_window)

    # Old workers can still write NULL. Never backfill a provider deadline.
    ActiveRecord::Migration.add_column :wasalx_rating_requests, :delivery_window, :jsonb, null: true
  end

  def self.down; end
end
