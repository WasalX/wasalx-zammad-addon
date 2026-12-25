# SPDX-License-Identifier: AGPL-3.0-only
require 'openssl'
# Copyright (c) 2026 WasalX

class Api::V1::WasalxWorkspaceSettingsController < ApplicationController
  prepend_before_action :authentication_check

  def create
    # Like routing configuration, only the bound machine may change workspace settings.
    raise Exceptions::Forbidden, 'Not authorized' unless Wasalx::ServiceIdentity.token_allowed?(current_user, @_token, 'runtime')

    body = request.raw_post
    timestamp = request.headers['X-Wasalx-Timestamp'].to_s
    signature = request.headers['X-Wasalx-Signature'].to_s
    valid = body.bytesize <= 4_096 && timestamp.match?(/\A[0-9]{10}\z/) && (Time.now.to_i - timestamp.to_i).abs <= 30
    raise Exceptions::Forbidden, 'Not authorized' unless valid
    expected = OpenSSL::HMAC.hexdigest('SHA256', ENV.fetch('WASALX_SERVICE_JWT_SECRET'), "#{timestamp}\n#{body}")
    raise Exceptions::Forbidden, 'Not authorized' unless signature.match?(/\A[a-f0-9]{64}\z/) && ActiveSupport::SecurityUtils.secure_compare(signature, expected)

    render json: Wasalx::WorkspaceSettings.call(JSON.parse(body))
  rescue JSON::ParserError, ArgumentError
    render json: { error_code: 'WORKSPACE_SETTINGS_INVALID' }, status: :bad_request
  end
end
