# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

module Wasalx
  # Applies the workspace's portal settings to the native settings they replace.
  # The request states the wanted value, so sending it again changes nothing.
  module WorkspaceSettings
    TIME_ZONE = 'timezone_default'.freeze

    def self.call(input)
      raise ArgumentError unless input.is_a?(Hash) && input.keys.sort == %w[instance_id tenant_id time_zone]
      raise Exceptions::Forbidden, 'Not authorized' unless input['tenant_id'] == ENV.fetch('WASALX_TENANT_ID') &&
                                                           input['instance_id'] == ENV.fetch('WASALX_ZAMMAD_INSTANCE_ID')

      zone = input['time_zone']
      # Reports read the same setting through ActiveSupport and fall back to UTC for a name it lacks.
      raise ArgumentError unless zone.is_a?(String) && zone.match?(%r{\A[A-Za-z0-9_+/-]{1,64}\z}) && ActiveSupport::TimeZone[zone]

      Setting.set(TIME_ZONE, zone) if Setting.get(TIME_ZONE) != zone
      { time_zone: zone }
    end
  end
end
