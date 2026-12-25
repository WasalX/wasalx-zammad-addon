# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

# The native scheduler runs this every minute.
class WasalxTargetAlertJob < ApplicationJob
  def perform
    Wasalx::TargetAlerts.run
  end
end
