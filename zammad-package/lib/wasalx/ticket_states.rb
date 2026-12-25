# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

module Wasalx
  # Administrators may rename the native states, so the type decides and the seeded name is only preferred.
  module TicketStates
    def self.current(type)
      states = Ticket::State.joins(:state_type).where(active: true, ticket_state_types: { name: type }).order(:id).to_a
      states.find { |state| state.name == type } || (type == 'closed' && states.find(&:default_close)) || states.first
    end
  end
end
