# frozen_string_literal: true
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require 'openssl'
# Reuse the real exact-token guard and its existing noninteractive fixtures.
load File.expand_path('zammad-service-identity-contract.rb', __dir__)

class Setting
  class << self
    attr_accessor :native, :writes
    def get(name); native[name]; end
    def set(name, value); self.writes += 1; native[name] = value; end
  end
end
module ActiveSupport
  class TimeZone
    def self.[](name); %w[Asia/Riyadh America/New_York UTC].include?(name) ? name : nil; end
  end
end
module ActiveSupport::SecurityUtils
  def self.secure_compare(left, right); OpenSSL.fixed_length_secure_compare(left, right); end
end
class ApplicationController
  def self.prepend_before_action(_name); end
  attr_accessor :request, :current_user, :response
  def render(json:, status: :ok); self.response = [status, json]; end
end
module Api
  module V1; end
end
package_root = ENV.fetch('WASALX_TEST_PACKAGE_ROOT', File.expand_path('../zammad-package', __dir__))
load File.join(package_root, 'lib/wasalx/workspace_settings.rb')
load File.join(package_root, 'app/controllers/api/v1/wasalx_workspace_settings_controller.rb')

class WorkspaceSettingsContract < Minitest::Test
  def setup
    identity = TenantServiceIdentityContract.new('fixture')
    identity.setup
    %w[human machine runtime privacy].each { |name| instance_variable_set("@#{name}", identity.instance_variable_get("@#{name}")) }
    ENV['WASALX_SERVICE_JWT_SECRET'] = 'fixture-only-shared-hmac-secret'
    Setting.native = { 'timezone_default' => 'Asia/Riyadh' }
    Setting.writes = 0
  end

  def payload(**changes)
    { 'tenant_id' => ENV['WASALX_TENANT_ID'], 'instance_id' => ENV['WASALX_ZAMMAD_INSTANCE_ID'],
      'time_zone' => 'America/New_York' }.merge(changes.transform_keys(&:to_s))
  end

  def post(value = payload, token: @runtime, user: @machine, timestamp: Time.now.to_i.to_s, signature: nil)
    body = JSON.generate(value)
    signature ||= OpenSSL::HMAC.hexdigest('SHA256', ENV['WASALX_SERVICE_JWT_SECRET'], "#{timestamp}\n#{body}")
    controller = Api::V1::WasalxWorkspaceSettingsController.new
    controller.current_user = user
    controller.instance_variable_set(:@_token, token)
    controller.request = OpenStruct.new(raw_post: body, headers: { 'X-Wasalx-Timestamp' => timestamp, 'X-Wasalx-Signature' => signature })
    controller.create
    controller.response
  end

  def test_time_zone_is_applied_once
    2.times { assert_equal [:ok, { time_zone: 'America/New_York' }], post }
    assert_equal 'America/New_York', Setting.native['timezone_default']
    assert_equal 1, Setting.writes
  end

  def test_invalid_settings_change_nothing
    [payload(time_zone: 'Mars/Base'), payload(time_zone: nil), payload(time_zone: ''), payload(extra: true), []].each do |value|
      assert_equal [:bad_request, { error_code: 'WORKSPACE_SETTINGS_INVALID' }], post(value)
    end
    assert_equal 0, Setting.writes
  end

  def test_only_the_bound_machine_of_this_workspace_is_allowed
    [
      -> { post(token: @privacy) },
      -> { post(user: @human) },
      -> { post(signature: 'a' * 64) },
      -> { post(timestamp: (Time.now.to_i - 31).to_s) },
      -> { post(payload(tenant_id: '90000000-0000-4000-8000-000000000009')) },
      -> { post(payload(instance_id: '90000000-0000-4000-8000-000000000009')) }
    ].each { |request| assert_raises(Exceptions::Forbidden, &request) }
    assert_equal 0, Setting.writes
  end
end
