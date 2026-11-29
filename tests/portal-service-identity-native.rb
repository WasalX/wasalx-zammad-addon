# SPDX-License-Identifier: AGPL-3.0-only
# Execute only in the isolated native Rails runner; all fixture writes roll back.
# Copyright (c) 2026 WasalX
raise 'Isolated native diagnostic required' unless ENV['WASALX_NATIVE_DIAGNOSTIC'] == 'true'

require 'securerandom'
require Rails.root.join('lib/wasalx/portal_service_identity')
assert = ->(value, message) { raise message unless value }
guard = Wasalx::ServiceIdentity
original_post = Wasalx::Client.method(:post)
original_actor = UserInfo.current_user_id
begin
  UserInfo.current_user_id = 1
  Transaction.execute do
    raise 'Existing identity receipt must not be replaced' if guard.handover_evidence?

    suffix = SecureRandom.hex(8)
    owner = User.create!(
      login: "fresh-owner-#{suffix}", email: "owner-#{suffix}@example.invalid", firstname: 'Synthetic Owner',
      active: true, verified: true, role_ids: Role.where(name: %w[Admin Agent]).pluck(:id),
      created_by_id: 1, updated_by_id: 1
    )
    subject = "fresh-owner-#{suffix}"
    Authorization.create!(user_id: owner.id, provider: 'openid_connect', uid: subject)
    tokens = guard::LEGACY_SCOPES.to_h do |purpose, scopes|
      token = Token.create!(
        user_id: owner.id, action: 'api', persistent: true,
        name: purpose == 'runtime' ? 'WasalX Service' : 'WasalX Privacy',
        preferences: { permission: scopes }
      )
      [purpose, token]
    end
    secrets = tokens.transform_values(&:token)
    before_users = User.count
    receipt = guard.provision_fresh!(owner: owner, subject: subject, email: owner.email, secrets: secrets)
    machine = User.find(receipt.fetch('automation_native_user_id'))
    assert.call(User.count == before_users + 1 && machine.id != owner.id, 'Exactly one separate machine required')
    assert.call(receipt['origin'] == 'FRESH' && !receipt.key?('legacy_native_user_id'),
                'Fresh receipt invented a predecessor')
    assert.call(machine.group_ids_access_map.empty? && machine.password.blank? && !machine.permissions?('admin'),
                'Machine received unapproved human authority')
    assert.call(tokens.all? { |purpose, token|
      token.reload.user_id == machine.id && token.token == secrets[purpose]
    }, 'Binding rotated values or changed token identity')
    guard.verify_startup!(receipt, secrets: secrets)

    business_hours = {
      'mon' => { 'active' => true, 'timeframes' => [['09:00', '12:00'], ['13:00', '23:59']] },
      'sun' => { 'active' => false, 'timeframes' => [['09:00', '17:00']] }
    }
    public_holidays = { '2027-01-01' => { 'active' => true, 'summary' => 'Example holiday' } }
    calendars = [public_holidays, {}].each_with_index.map do |holidays, index|
      Calendar.create!(
        name: "Service catalog #{suffix} #{index}",
        timezone: 'America/New_York',
        default: false,
        business_hours: business_hours,
        public_holidays: holidays,
        created_by_id: 1,
        updated_by_id: 1
      )
    end
    http = ActionDispatch::Integration::Session.new(Rails.application)
    http.host!('localhost')
    catalog_path = '/api/v1/wasalx/service/catalog'
    runtime_headers = { 'Authorization' => "Token token=#{secrets.fetch('runtime')}" }
    http.get(catalog_path, headers: runtime_headers)
    assert.call(http.response.status == 200, 'Runtime service could not read calendar catalog')
    entries = JSON.parse(http.response.body).fetch('calendars').index_by { |entry| entry.fetch('id') }
    calendars.zip([public_holidays, {}]).each do |calendar, holidays|
      entry = entries.fetch(calendar.id)
      assert.call(entry.fetch('business_hours') == business_hours, 'Catalog changed stored business hours')
      assert.call(entry.fetch('public_holidays') == holidays, 'Catalog changed stored public holidays')
    end
    assert.call(!machine.permissions?('admin.calendar'), 'Runtime service received calendar administration')
    http.get(catalog_path, headers: { 'Authorization' => "Token token=#{secrets.fetch('privacy')}" })
    assert.call(http.response.status == 403, 'Privacy service could read calendar catalog')

    before = [User.count, receipt, tokens.transform_values { |token| token.reload.attributes }]
    begin
      guard.provision_fresh!(owner: owner, subject: subject, email: owner.email, secrets: secrets)
      raise 'Fresh initialization was replayed'
    rescue guard::Conflict
      # Fresh initialization must reject replay once the identity is bound.
    end
    after = [User.count, guard.receipt, tokens.transform_values { |token| token.reload.attributes }]
    assert.call(before == after, 'Rejected initialization mutated identity')
    portal_id = SecureRandom.uuid
    payload = {
      'action' => 'APPLY', 'tenant_id' => ENV.fetch('WASALX_TENANT_ID'),
      'instance_id' => ENV.fetch('WASALX_ZAMMAD_INSTANCE_ID'), 'user_id' => portal_id,
      'subject' => subject, 'email' => owner.email, 'name' => 'Synthetic Owner', 'role' => 'tenant_owner',
      'state' => 'ACTIVE', 'revision' => 1, 'native_user_id' => nil, 'adopt_user_id' => nil
    }
    projected = Wasalx::MembershipProjection.call(payload, service_user: machine)
    assert.call(projected[:state] == 'READY' && projected[:native_user_id] == owner.id.to_s,
                'Configured real owner was not projected automatically')
    assert.call(Wasalx::MembershipProjection.call(payload, service_user: machine) == projected,
                'Owner projection replay drifted identity')
    allowed = true
    Wasalx::Client.define_singleton_method(:post) do |path, input, scope:, **_options|
      expected_path = '/internal/v1/zammad/membership/check'
      raise 'Unexpected private request' unless path == expected_path && scope == 'zammad:membership'

      {
        'allowed' => allowed && input[:user_id] == portal_id,
        'authentication_policy' => {
          'subject' => subject, 'mfa_required' => true, 'session_timeout_minutes' => 60, 'policy_version' => 1,
          'mfa_amr_values' => ['mfa'], 'mfa_acr_values' => []
        }
      }
    end
    assert.call(guard.owner!(receipt).id == owner.id, 'Current owner proof failed')
    envelope = {
      'tenant_id' => ENV.fetch('WASALX_TENANT_ID'), 'instance_id' => ENV.fetch('WASALX_ZAMMAD_INSTANCE_ID'),
      'actor' => {
        'user_id' => portal_id, 'revision' => 1, 'native_user_id' => owner.id.to_s,
        'subject' => subject, 'email' => owner.email
      },
      'operation' => 'IDENTITY_STATUS',
      'input' => {
        'configured_runtime_sha256' => Digest::SHA256.hexdigest(secrets['runtime']),
        'configured_privacy_sha256' => Digest::SHA256.hexdigest(secrets['privacy'])
      }
    }
    invoke = ->(operation, input) do
      value = envelope.merge('operation' => operation, 'input' => envelope['input'].merge(input))
      Wasalx::PortalServiceIdentity.new(
        actor: owner, token: tokens['runtime'], envelope: value, authorizer: -> { guard.owner!(receipt) }
      ).call
    end
    group = Group.create!(name: "Fresh service proof #{suffix}", active: true, created_by_id: owner.id,
                          updated_by_id: owner.id)
    status = invoke.call('IDENTITY_STATUS', { 'teams_after' => (group.id - 1).to_s })
    item = status[:groups].find { |row| row[:id] == group.id.to_s }
    assert.call(status[:portal_ready] && !item[:enabled] && !status[:can_complete],
                'Fresh readiness/grant/retirement semantics drifted')
    id = SecureRandom.uuid
    mutation = { 'request_id' => id, 'team_id' => group.id.to_s, 'expected_version' => item[:version],
                 'enabled' => true }
    result = invoke.call('IDENTITY_GRANT', mutation)
    assert.call(result[:state] == 'APPLIED' && machine.reload.group_ids_access_map[group.id] == ['full'],
                'Explicit machine grant was not persisted')
    lookup = { 'request_id' => id, 'kind' => 'IDENTITY_GRANT', 'team_id' => group.id.to_s, 'action' => 'LOOKUP' }
    assert.call(invoke.call('IDENTITY_RECEIPT', lookup)['state'] == 'APPLIED', 'Lost grant response not recoverable')
    cancelled = SecureRandom.uuid
    cancel = { 'request_id' => cancelled, 'kind' => 'IDENTITY_GRANT', 'team_id' => group.id.to_s,
               'action' => 'CANCEL_IF_UNADMITTED' }
    assert.call(invoke.call('IDENTITY_RECEIPT', cancel)[:state] == 'NOT_APPLIED',
                'Explicit cancellation did not persist')
    begin
      invoke.call('IDENTITY_GRANT', mutation.merge('request_id' => cancelled, 'enabled' => false))
      raise 'Cancelled original admitted'
    rescue Wasalx::PortalServiceIdentity::Conflict
      # The cancellation receipt must reject the original grant.
    end
    allowed = false
    begin
      invoke.call('IDENTITY_GRANT', mutation.merge('request_id' => SecureRandom.uuid, 'enabled' => false))
      raise 'Revoked owner admitted'
    rescue guard::Conflict
      # The revoked owner must fail authorization before a grant can run.
    end
    puts JSON.generate({ fixture: 'fresh-service-identity', owner_projected: true, no_native_browser: true,
                         machine_separate: true, calendar_catalog: true, grant_saved: true, durable_recovery: true,
                         cancellation_fenced: true, revoked_denied: true })
    raise ActiveRecord::Rollback
  end
ensure
  Wasalx::Client.define_singleton_method(:post, original_post)
  UserInfo.current_user_id = original_actor
end
