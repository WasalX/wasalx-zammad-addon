# SPDX-License-Identifier: AGPL-3.0-only
require 'digest'
# Copyright (c) 2026 WasalX

module Wasalx
  # Gives a person who accepted an invitation the teams it names, once per
  # invitation. A replay answers from the receipt, so a later manual change stays.
  class InvitedTeams
    ACTION = 'GRANT_TEAMS'
    KIND = 'INVITATION_TEAMS'
    KEYS = %w[action tenant_id instance_id user_id native_user_id revision invitation_id teams].sort.freeze
    ROLES = %w[supervisor agent].freeze
    LIMIT = 20

    def self.call(payload, service_user:)
      validate!(payload)
      invitation = payload.fetch('invitation_id').downcase
      member = payload.fetch('user_id').downcase
      digest = ServiceIdentity.digest(payload.slice('user_id', 'invitation_id', 'teams'))
      Transaction.execute do
        lock = Digest::SHA256.hexdigest("portal-admin:#{invitation}")[0, 15].to_i(16)
        WasalxAdminOperation.connection.execute("SELECT pg_advisory_xact_lock(#{lock})")
        if (receipt = WasalxAdminOperation.find_by(operation_id: invitation))
          same = receipt.kind == KIND && receipt.portal_user_id == member && receipt.request_sha256 == digest
          next same ? normalized_result(receipt.result, payload.fetch('teams')) : { state: 'CONFLICT' }
        end

        wanted = payload.fetch('teams').to_h { |team| [team['team_id'], team['access']] }
        # Same lock order as a manual change: the team, the membership, the person.
        # A team that was deleted or turned off since the invitation is left out.
        requested_team_ids = wanted.keys.sort
        teams = Group.lock.where(id: wanted.keys.map(&:to_i), active: true).order(:id).to_a.map { |group| group.id.to_s }
        missing_team_ids = requested_team_ids - teams
        row = WasalxMembership.lock.find_by(portal_user_id: member, tenant_id: payload['tenant_id'], instance_id: payload['instance_id'])
        user = row&.user_id && User.lock.find_by(id: row.user_id)
        next({ state: 'UNAVAILABLE' }) unless user && ready?(row, user, payload)

        if teams.any?
          map = PortalTeamAdministration.saved_map(user)
          # An invitation only adds: access the account already has is never lowered.
          teams.each { |id| map[id] = combined(map[id], wanted.fetch(id)) }
          user.group_ids_access_map = map
          user.updated_by_id = service_user.id
          user.save!
        end
        result = {
          state: missing_team_ids.empty? ? 'APPLIED' : 'PARTIAL',
          requested_team_ids: requested_team_ids,
          applied_team_ids: teams,
          missing_team_ids: missing_team_ids,
          # Kept for older control-plane readers during the expand/contract window.
          team_ids: teams,
        }
        WasalxAdminOperation.create!(operation_id: invitation, portal_user_id: member, native_user_id: user.id,
                                     kind: KIND, target_id: nil, request_sha256: digest, result: result)
        result
      end
    end

    def self.ready?(row, user, payload)
      row.member_state == 'ACTIVE' && ROLES.include?(row.portal_role) && row.revision == payload['revision'] &&
        user.id.to_s == payload['native_user_id'] && !ServiceIdentity.automation?(user) &&
        MembershipProjection.native_access_matches?(user, row.portal_role, row.member_state)
    end

    def self.combined(current, added)
      access = Array(current) | added
      access.include?('full') ? ['full'] : access
    end

    # Receipts written before the explicit partial-result contract are upgraded
    # from their legacy team_ids field. A reduced legacy receipt is surfaced as
    # PARTIAL on replay so it cannot stay silently settled.
    def self.normalized_result(result, requested)
      return result if result.is_a?(Hash) && (result.key?('requested_team_ids') || result.key?(:requested_team_ids))

      requested_team_ids = requested.map { |team| team['team_id'] }.sort
      legacy_team_ids = result.is_a?(Hash) ? (result['team_ids'] || result[:team_ids]) : nil
      applied_team_ids = Array(legacy_team_ids).map(&:to_s).sort
      missing_team_ids = requested_team_ids - applied_team_ids
      {
        'state' => missing_team_ids.empty? ? 'APPLIED' : 'PARTIAL',
        'requested_team_ids' => requested_team_ids,
        'applied_team_ids' => applied_team_ids,
        'missing_team_ids' => missing_team_ids,
        'team_ids' => applied_team_ids,
      }
    end

    def self.validate!(payload)
      raise ArgumentError unless payload.is_a?(Hash) && payload.keys.sort == KEYS && payload['action'] == ACTION
      raise ArgumentError unless %w[tenant_id instance_id user_id invitation_id].all? { |key| payload[key].is_a?(String) && MembershipProjection::UUID.match?(payload[key]) }
      raise ArgumentError unless payload['tenant_id'] == ENV.fetch('WASALX_TENANT_ID') && payload['instance_id'] == ENV.fetch('WASALX_ZAMMAD_INSTANCE_ID')
      raise ArgumentError unless payload['revision'].is_a?(Integer) && payload['revision'].positive?
      raise ArgumentError unless id?(payload['native_user_id'])

      teams = payload['teams']
      raise ArgumentError unless teams.is_a?(Array) && teams.length.between?(1, LIMIT) && teams.all? { |team| team?(team) }
      raise ArgumentError unless teams.uniq { |team| team['team_id'] }.length == teams.length
    end

    def self.team?(team)
      return false unless team.is_a?(Hash) && team.keys.sort == %w[access team_id] && id?(team['team_id'])

      access = team['access']
      access.is_a?(Array) && access.any? && access.uniq == access &&
        (access == ['full'] || (access - PortalTeamAdministration::ACCESS).empty?)
    end

    def self.id?(value)
      value.is_a?(String) && MembershipProjection::ID.match?(value)
    end
  end
end
