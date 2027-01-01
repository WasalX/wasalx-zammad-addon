# frozen_string_literal: true
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

require_relative '../../../../lib/wasalx/portal_delegation'

class Api::V1::WasalxMailboxOauthTargetsController < ApplicationController
  prepend_before_action :authentication_check

  PURPOSE = 'wasalx.mailbox-oauth-target.v1'
  PATH = '/api/v1/wasalx/mailbox-oauth/target'
  Invalid = Wasalx::PortalDelegation::Invalid

  # Reject ambiguous signed selections before a JSON decoder can silently replace a field.
  class Fields < Hash
    def []=(key, value)
      raise Invalid if key?(key)

      super
    end
  end

  def create
    response.headers['Cache-Control'] = 'private, no-store'
    result = Wasalx::MailboxOauth.protect do
      # The service receipt, membership, team and channel must describe one current snapshot.
      Channel.uncached do
        Channel.transaction(isolation: :repeatable_read) do
          raise Invalid unless Wasalx::ServiceIdentity.token_allowed?(current_user, @_token, 'runtime')

          selection = signed_selection
          actor = authorized_actor(selection)
          channel = Channel.find(selection.fetch('mailbox_id').to_i)
          binding, team = Wasalx::MailboxOauth.target_for(channel, selection.fetch('protocol'))
          { actor: actor, binding: binding,
            team: { id: team.id.to_s, version: Wasalx::PortalTeamAdministration.version(team),
                    active: team.active, can_manage: true } }
        end
      end
    end
    render json: result
  rescue Wasalx::MailboxOauth::Unavailable
    render json: { error_code: 'MAILBOX_TARGET_UNAVAILABLE' }, status: :forbidden
  end

  private

  def signed_selection
    raise Invalid unless request.ssl? && request.request_method == 'POST' && request.fullpath == PATH &&
                         request.media_type == 'application/json'

    body = request.raw_post
    key = ENV.fetch('WASALX_SERVICE_JWT_SECRET')
    raise Invalid unless body.bytesize <= 4096 && key.bytesize.between?(32, 512) && !key.match?(/[[:cntrl:]]/)

    Wasalx::PortalDelegation.verify_signature!(
      body, request.headers['X-Wasalx-Timestamp'].to_s, request.headers['X-Wasalx-Signature'].to_s,
      secret: key, purpose: PURPOSE, path: PATH
    )
    selection = JSON.parse(body, object_class: Fields)
    Wasalx::PortalDelegation.keys!(selection, %w[purpose tenant_id instance_id actor mailbox_id protocol])
    raise Invalid unless selection['purpose'] == PURPOSE && selection['tenant_id'] == ENV.fetch('WASALX_TENANT_ID') &&
                         selection['instance_id'] == ENV.fetch('WASALX_ZAMMAD_INSTANCE_ID') &&
                         selection['mailbox_id'].is_a?(String) &&
                         Wasalx::MembershipProjection::ID.match?(selection['mailbox_id'])

    selection
  end

  # The signed request identifies the grant owner. It carries no interactive session or role claims.
  def authorized_actor(selection)
    actor = selection.fetch('actor')
    Wasalx::PortalDelegation.keys!(actor, %w[user_id native_user_id revision])
    raise Invalid unless actor['user_id'].is_a?(String) && Wasalx::PortalDelegation::UUID.match?(actor['user_id']) &&
                         actor['native_user_id'].is_a?(String) && Wasalx::MembershipProjection::ID.match?(actor['native_user_id']) &&
                         actor['revision'].is_a?(Integer) && actor['revision'].between?(1, 9_007_199_254_740_991)

    # Only the owner projection has the broker's required settings:write permission.
    row = WasalxMembership.find_by!(tenant_id: selection['tenant_id'], instance_id: selection['instance_id'],
                                   portal_user_id: actor['user_id'], member_state: 'ACTIVE')
    raise Invalid unless row.portal_user_id == actor['user_id'] && row.user_id.to_s == actor['native_user_id'] &&
                         row.revision == actor['revision'] && row.portal_role == 'tenant_owner'

    user = User.find(row.user_id)
    raise Invalid unless user.active && !Wasalx::ServiceIdentity.automation?(user) &&
                         Wasalx::MembershipProjection.native_access_matches?(user, row.portal_role, row.member_state) &&
                         Wasalx::PortalDelegation.text?(row.subject, 320) &&
                         Authorization.where(provider: 'openid_connect', uid: row.subject).limit(2).pluck(:user_id) == [user.id] &&
                         %w[ticket.agent admin.channel_email admin.group].all? { |permission| user.permissions?(permission) }

    { user_id: row.portal_user_id, native_user_id: user.id.to_s, revision: row.revision }
  end
end
