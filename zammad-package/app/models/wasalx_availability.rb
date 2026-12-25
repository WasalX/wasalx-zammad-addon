# SPDX-License-Identifier: AGPL-3.0-only
class WasalxAvailability < ActiveRecord::Base
# Copyright (c) 2026 WasalX
  self.table_name = 'wasalx_availabilities'

  # People are available until they say otherwise; no row means available.
  def self.away_ids(user_ids)
    where(user_id: user_ids, available: false).pluck(:user_id)
  end
end
