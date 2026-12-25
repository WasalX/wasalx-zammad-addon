# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require_relative 'portal_setup_operation'

module Wasalx
  # A person's own switch. Native out-of-office needs a replacement and forwards work, so it is not used.
  class PortalAvailability
    include PortalSetupOperation
    AVAILABILITY_WRITES = %w[AVAILABILITY_SAVE].freeze
    RECEIPT_DAYS = 30

    def self.owners(users)
      away = WasalxAvailability.away_ids(users.map(&:id))
      users.map { |user| { id: user.id.to_s, name: user.fullname, available: !away.include?(user.id) } }
    end

    def call
      case @kind
      when 'AVAILABILITY_SHOW'
        keys!([])
        row = WasalxAvailability.find_by(user_id: @actor.id)
        { available: row.nil? || row.available, since: row&.changed_at&.utc&.iso8601(6) }
      when 'AVAILABILITY_SAVE' then save
      else raise ArgumentError
      end
    end

    private

    def save
      exact_keys!(%w[operation_id available])
      available = @input['available']
      raise ArgumentError unless [true, false].include?(available)
      apply!(@actor.id.to_s) do
        lock!("portal-availability:#{@actor.id}")
        row = WasalxAvailability.find_or_initialize_by(user_id: @actor.id)
        row.update!(available: available, changed_at: Time.now.utc) if row.new_record? || row.available != available
        # Receipts only have to outlive a retry; they must not become an attendance record.
        WasalxAdminOperation.where(kind: @kind, native_user_id: @actor.id).where('created_at < ?', Time.now.utc - RECEIPT_DAYS * 86_400).delete_all
        { available: available, since: row.changed_at.utc.iso8601(6) }
      end
    end
  end
end
