# frozen_string_literal: true
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

require 'time'
# Exercise the real receipt, machine and exact token checks against their existing fixtures.
require_relative 'zammad-service-identity-contract'
require_relative '../zammad-package/lib/wasalx/membership_projection'
require_relative '../zammad-package/lib/wasalx/portal_team_administration'
require_relative '../zammad-package/lib/wasalx/portal_mailbox_administration'
require_relative '../zammad-package/app/models/wasalx/mailbox_oauth'

class Hash
  def deep_stringify_keys
    transform_keys(&:to_s).transform_values { |v| v.is_a?(Hash) ? v.deep_stringify_keys : v }
  end
end

class ApplicationController
  def self.prepend_before_action(name) = (raise unless name == :authentication_check)
  attr_accessor :request, :current_user, :response

  def render(json:, status: :ok) = [status, JSON.parse(JSON.generate(json))]
end

module Api
  module V1; end
end
require_relative '../zammad-package/app/controllers/api/v1/wasalx_mailbox_oauth_targets_controller'

class TargetRows < Array
  def order(*) = self
  def limit(count) = TargetRows.new(first(count))
  def pluck(*keys) = map { |row| keys.one? ? row.public_send(keys.first) : keys.map { |key| row.public_send(key) } }
end

module TargetTable
  attr_accessor :rows

  def where(**criteria)
    TargetRows.new(rows.select { |row| criteria.all? { |key, value| row.public_send(key) == value } })
  end

  def find_by!(**criteria) = where(**criteria).fetch(0)
end

class Authorization; extend TargetTable; end
class WasalxMembership; extend TargetTable; end
class Group; extend TargetTable; end
class EmailAddress; extend TargetTable; end

class Channel
  extend TargetTable
  def self.uncached = yield
  def self.transaction(isolation:)
    raise unless isolation == :repeatable_read

    yield
  end

  def self.find(id) = find_by!(id: id)
end

class MailboxOauthTargetContract < Minitest::Test
  NOW = Time.utc(2027, 1, 1)
  PURPOSE = 'wasalx.mailbox-oauth-target.v1'
  PATH = '/api/v1/wasalx/mailbox-oauth/target'
  KEY = 'synthetic-current-mailbox-signing-key'
  ADDRESS = 'support@example.test'
  DENIED = [:forbidden, { 'error_code' => 'MAILBOX_TARGET_UNAVAILABLE' }].freeze

  def setup
    identity = TenantServiceIdentityContract.new('fixture')
    identity.setup
    @human, @machine = User.records.values_at(4, 5)
    @runtime, @privacy = Token.records.values_at(11, 12)
    @human.permission_names = %w[admin.channel_email admin.group ticket.agent]
    @human.role_names = %w[Admin Agent]
    ENV['WASALX_SERVICE_JWT_SECRET'] = KEY
    ENV['WASALX_MAIL_ALLOWED_HOSTS'] = Wasalx::MailboxOauth::HOSTS.values.flatten.join(',')
    @actor = { 'user_id' => '30000000-0000-4000-8000-000000000003', 'native_user_id' => '4', 'revision' => 7 }
    @payload = { 'purpose' => PURPOSE, 'tenant_id' => ENV.fetch('WASALX_TENANT_ID'),
                 'instance_id' => ENV.fetch('WASALX_ZAMMAD_INSTANCE_ID'), 'actor' => @actor,
                 'mailbox_id' => '9', 'protocol' => 'imap' }
    @membership = OpenStruct.new(tenant_id: @payload['tenant_id'], instance_id: @payload['instance_id'],
                                 portal_user_id: @actor['user_id'], user_id: 4, revision: 7, subject: 'operator',
                                 member_state: 'ACTIVE', portal_role: 'tenant_owner')
    WasalxMembership.rows = [@membership]
    Authorization.rows = [OpenStruct.new(provider: 'openid_connect', uid: 'operator', user_id: 4)]
    @group = OpenStruct.new(id: 8, name: 'Support', note: nil, updated_at: NOW, email_address_id: 20, active: true)
    Group.rows = [@group]
    EmailAddress.rows = [OpenStruct.new(id: 20, email: ADDRESS, channel_id: 9, name: 'Support', active: true)]
    @channel = OpenStruct.new(id: 9, group_id: 8, area: 'Email::Account', active: true, preferences: {})
    Channel.rows = [@channel]
    configure('google_workspace')
  end

  def configure(provider)
    @channel.options = Wasalx::MailboxOauth.options(provider, ADDRESS)
    verify
  end

  def verify
    @version = Wasalx::PortalMailboxAdministration.version_for(
      @channel, 20, [[20, ADDRESS, 'Support', true]]
    )
    @channel.preferences['wasalx_mail_verification'] = { 'state' => 'VERIFIED', 'version' => @version }
  end

  def post(payload = @payload, user: @machine, token: @runtime, key: KEY, offset: 0, purpose: PURPOSE,
           path: PATH, method: 'POST', body: JSON.generate(payload), raw: body, **request)
    timestamp = (NOW.to_i + offset).to_s
    signed = "#{purpose}\n#{method}\n#{path}\n#{timestamp}\n#{body}"
    headers = { 'X-Wasalx-Timestamp' => timestamp, 'X-Wasalx-Signature' => OpenSSL::HMAC.hexdigest('SHA256', key, signed) }
    controller = Api::V1::WasalxMailboxOauthTargetsController.new
    controller.current_user = user
    controller.instance_variable_set(:@_token, token)
    controller.request = OpenStruct.new({ raw_post: raw, headers: headers, ssl?: true, request_method: 'POST',
                                          fullpath: PATH, media_type: 'application/json' }.merge(request))
    controller.response = OpenStruct.new(headers: {})
    result = Time.stub(:now, NOW) { controller.create }
    assert_equal 'private, no-store', controller.response.headers['Cache-Control']
    result
  end

  def test_returns_only_the_authoritative_driver_binding_actor_and_team_show_version
    %w[google_workspace microsoft_365].product(%w[imap smtp]).each do |provider, protocol|
      configure(provider)
      binding = @payload.slice('tenant_id', 'instance_id', 'mailbox_id').merge(
        'protocol' => protocol, 'team_id' => '8', 'configuration_revision' => @version,
        'mailbox_address' => ADDRESS, 'provider' => provider
      )
      version = OpenSSL::HMAC.hexdigest('SHA256', KEY, JSON.generate([8, 'Support', nil, true, NOW.iso8601(6)]))
      team = { 'id' => '8', 'version' => version, 'active' => true, 'can_manage' => true }
      assert_equal [:ok, { 'actor' => @actor, 'team' => team, 'binding' => binding }],
                   post(@payload.merge('protocol' => protocol))
    end
    before = post.last
    @group.updated_at = NOW + 1
    after = post.last
    refute_equal before.fetch('team').fetch('version'), after.fetch('team').fetch('version')
    assert_equal before.fetch('binding'), after.fetch('binding')
  end

  def test_requires_current_machine_runtime_token_and_signed_https_request
    [{ token: nil }, { token: @privacy }, { user: @human }, { key: 'previous' },
     { offset: -31 }, { offset: 6 }, { purpose: 'wasalx.portal-workspace.v1' }, { path: '/' }, { method: 'GET' },
     { raw: JSON.generate(@payload) + ' ' }, { fullpath: "#{PATH}?extra" }, { request_method: 'GET' },
     { ssl?: false }, { media_type: 'text/plain' }, { body: '{' },
     { body: JSON.generate(@payload) + (' ' * 4096) }].each { |options| assert_equal DENIED, post(**options) }
    [-30, 5].each { |offset| assert_equal :ok, post(offset: offset).first }
    @runtime.expired = true
    assert_equal DENIED, post
    @runtime.expired = false
    Setting.value['phase'] = 'PREPARED'
    assert_equal DENIED, post
  end

  def test_rotation_rejects_a_previously_valid_signature_even_after_reverification
    assert_equal :ok, post.first
    rotated = 'synthetic-rotated-mailbox-signing-key'
    ENV['WASALX_SERVICE_JWT_SECRET'] = rotated
    verify
    assert_equal DENIED, post
    assert_equal :ok, post(key: rotated).first
  end

  def test_rejects_wrong_scope_or_non_exact_selection_and_actor
    body = JSON.generate(@payload)
    assert_equal DENIED, post(body: body.sub('{', '{"mailbox_id":"8",'))
    assert_equal DENIED, post(body: body.sub('"actor":{', '"actor":{"revision":6,'))
    [{ 'purpose' => 'other' }, { 'tenant_id' => @payload['instance_id'] }, { 'instance_id' => @payload['tenant_id'] },
     { 'mailbox_id' => 9 }, { 'mailbox_id' => '09' }, { 'mailbox_id' => '10' }, { 'protocol' => 'pop3' },
     { 'team_id' => '8' }, { 'provider' => 'google_workspace' }, { 'binding' => {} }].each do |change|
      assert_equal DENIED, post(@payload.merge(change))
    end
    [{ 'user_id' => @payload['tenant_id'] }, { 'native_user_id' => '5' }, { 'native_user_id' => 4 },
     { 'revision' => 6 }, { 'revision' => 7.0 }, { 'revision' => '7' }, { 'role' => 'tenant_admin' }].each do |change|
      assert_equal DENIED, post(@payload.merge('actor' => @actor.merge(change)))
    end
  end

  def test_fresh_membership_oidc_and_native_permissions_are_required
    [-> { @membership.tenant_id = @payload['instance_id'] }, -> { @membership.instance_id = @payload['tenant_id'] },
     -> { @membership.member_state = 'SUSPENDED' }, -> { @membership.revision += 1 },
     -> { @membership.portal_role = 'tenant_admin' }, -> { @membership.portal_role = 'agent' }, -> { @human.active = false }, -> { @human.role_names.delete('Agent') },
     -> { @human.permission_names << 'wasalx_service' }, -> { Authorization.rows.first.user_id = 6 },
     -> { Authorization.rows << Authorization.rows.first.dup }, -> { @membership.subject = 'replaced' },
     *@human.permission_names.map { |name| -> { @human.permission_names.delete(name) } }].each do |change|
      setup
      assert_equal :ok, post.first
      change.call
      assert_equal DENIED, post
    end
  end

  def test_active_verified_single_team_sender_and_exact_profile_are_required
    [-> { @channel.active = false }, -> { @channel.area = 'Email::Notification' },
     -> { @channel.preferences.clear }, -> { @channel.preferences['wasalx_mail_revision'] = 2 },
     -> { @group.active = false }, -> { @group.email_address_id = 21 }, -> { @channel.group_id = 7 },
     -> { EmailAddress.rows.first.active = false }, -> { EmailAddress.rows << EmailAddress.rows.first.dup },
     -> { EmailAddress.rows.first.email = 'other@example.test' }, -> { ENV['WASALX_MAIL_ALLOWED_HOSTS'] = '' },
     -> { @channel.options[:outbound][:options][:ssl_verify] = false; verify },
     -> { @channel.options[:inbound][:options][:port] = 993.0; verify },
     -> { @channel.options[:inbound][:options][:password] = 'synthetic'; verify },
     -> { @channel.options = { inbound: { adapter: 'imap' }, outbound: { adapter: 'smtp' } }; verify }].each do |change|
      setup
      change.call
      original = Marshal.dump(@channel)
      assert_equal DENIED, post
      assert_equal original, Marshal.dump(@channel)
    end
  end
end
