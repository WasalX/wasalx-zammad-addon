# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

# Automation leaves a conversation with the team instead of giving it to someone who is away.
# A person can still choose any owner. The worker checks a bot handoff itself, before it names a person,
# because it must read the assignment back exactly; its later updates are therefore kept as sent.
module Ticket::RespectsWasalxAvailability
  extend ActiveSupport::Concern

  included do
    # Run before native history, assignment-time and notification callbacks read the change.
    before_create :keep_away_owner_unassigned, prepend: true
    before_update :keep_away_owner_unassigned, prepend: true
  end

  private

  def keep_away_owner_unassigned
    return true unless will_save_change_to_owner_id? && owner_id.to_i > 1
    actor = UserInfo.current_user_id
    system = actor.nil? || actor == 1
    return true unless system || (new_record? && Wasalx::ServiceIdentity.automation?(User.find_by(id: actor)))
    return true if WasalxAvailability.away_ids([owner_id]).empty?

    self.owner_id = new_record? ? 1 : owner_id_in_database || 1
    true
  end
end
