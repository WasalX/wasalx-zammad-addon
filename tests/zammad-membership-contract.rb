# frozen_string_literal: true

# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require 'minitest/autorun'
require 'ostruct'
require 'json'
require 'pathname'

module ActiveSupport
  module Concern
    def included(base = nil)
      super if base
    end
  end
end

MEMBERSHIP_PACKAGE_ROOT = ENV.fetch('WASALX_TEST_PACKAGE_ROOT', File.expand_path('../zammad-package', __dir__))
%w[client service_identity session_assurance membership_access membership_projection].each do |library|
  require File.join(MEMBERSHIP_PACKAGE_ROOT, 'lib/wasalx', library)
end

module Exceptions
  class NotAuthorized < StandardError; end
end

module ActiveRecord
  class ActiveRecordError < StandardError; end
  class ConnectionNotDefined < ActiveRecordError; end

  module SessionStore
    class Session
      class << self
        attr_accessor :records

        def find_by(session_id:); records[session_id]; end
      end
    end
  end

  class Base
    class << self
      attr_accessor :pool, :opened, :removed

      def connection_pool
        pool || raise(ConnectionNotDefined)
      end

      def establish_connection
        self.opened += 1
        self.pool = Object.new.tap { |value| value.define_singleton_method(:with_connection) { |&block| block.call } }
      end

      def remove_connection
        self.removed += 1
        self.pool = nil
      end
    end
  end
end

module Wasalx
  # Machine authority has its own contract suite; these membership fixtures are human-only.
  module ServiceIdentity
    def self.automation?(_user); false; end
    def self.token_allowed?(_user, _token, _purpose); false; end
  end

  class Client
    class RequestFailed < StandardError; end
    class << self
      attr_accessor :response, :calls

      def post(path, payload, scope:)
        self.calls << [path, payload, scope]
        raise response if response.is_a?(Exception)

        response
      end
    end
  end
end

class WasalxMembership
  class << self
    attr_accessor :records

    def find_by(user_id:)
      records[user_id.to_i]
    end
  end
end

class User
  class << self
    attr_accessor :record, :query_error

    def find_by(id:)
      raise query_error if query_error

      record if record&.id == id
    end
  end
end

class Sessions
  class Event; end
  class << self
    attr_accessor :records

    def get(id); records[id]; end
  end
end

class SessionsController; end
# The image compatibility gate supplies actual pinned native source. No socket
# implementation is copied into the fixture or substituted with a fake sender.
if ENV['WASALX_TEST_NATIVE_ROOT']
  class WebsocketServer
    def self.cattr_reader(*names); singleton_class.attr_reader(*names); end
  end
  load File.join(ENV.fetch('WASALX_TEST_NATIVE_ROOT'), 'lib/sessions/event/base.rb')
  load File.join(ENV.fetch('WASALX_TEST_NATIVE_ROOT'), 'lib/websocket_server.rb')
end
class Authorization
  class Provider
    class AccountError < StandardError; end
  end
  class << self
    attr_accessor :record, :created

    def transaction; yield; end
    def connection; self; end
    def execute(_sql); end
    def find_by(**_args); record; end
    def create_from_hash(_hash, _user = nil); self.created += 1; :legacy_created; end
  end
  singleton_class.prepend(Wasalx::MembershipAccess::OidcCreation)
end

class MembershipContractTest < Minitest::Test
  def setup
    WasalxMembership.records = {}
    Wasalx::Client.calls = []
    Wasalx::Client.response = { 'allowed' => true, 'authentication_policy' => {
      'mfa_required' => false, 'session_timeout_minutes' => 480, 'policy_version' => 1, 'subject' => 'stable-subject',
      'mfa_amr_values' => ['mfa'], 'mfa_acr_values' => []
    } }
    @user = OpenStruct.new(id: 12, active: true, roles: [OpenStruct.new(name: 'Agent')])
    @membership = OpenStruct.new(portal_user_id: '30000000-0000-4000-8000-000000000003', subject: 'stable-subject',
                                 revision: 4, member_state: 'ACTIVE', portal_role: 'agent')
    User.record = @user
    User.query_error = nil
    ActiveRecord::Base.pool = nil
    ActiveRecord::Base.opened = ActiveRecord::Base.removed = 0
    Sessions.records = {}
    ActiveRecord::SessionStore::Session.records = { 'native-session' => OpenStruct.new(data: { 'user_id' => 12 }, created_at: Time.now) }
    Authorization.record = nil
    Authorization.created = 0
  end

  def test_legacy_guard_owns_only_missing_pool_and_always_cleans_it
    Sessions.records['staff'] = { user: { 'id' => 12 } }
    assert Wasalx::MembershipAccess.legacy_allowed?('staff', { 'id' => 12 })
    assert_equal [1, 1, nil], [ActiveRecord::Base.opened, ActiveRecord::Base.removed, ActiveRecord::Base.pool]
    borrowed = ActiveRecord::Base.establish_connection
    assert Wasalx::MembershipAccess.legacy_allowed?('staff')
    assert_same borrowed, ActiveRecord::Base.pool
    assert_equal 1, ActiveRecord::Base.removed
    ActiveRecord::Base.remove_connection
    User.query_error = ActiveRecord::ActiveRecordError.new('Synthetic unavailable database')
    refute Wasalx::MembershipAccess.legacy_allowed?('staff')
    assert_nil ActiveRecord::Base.pool
    assert_equal 3, ActiveRecord::Base.removed
    User.query_error = RuntimeError.new('Synthetic unexpected failure')
    assert_raises(RuntimeError) { Wasalx::MembershipAccess.legacy_allowed?('staff') }
    assert_nil ActiveRecord::Base.pool
    assert_equal 4, ActiveRecord::Base.removed
  end

  def test_legacy_public_and_removed_session_paths_do_not_open_database
    assert Wasalx::MembershipAccess.legacy_allowed?('public')
    refute Wasalx::MembershipAccess.legacy_allowed?('removed', { 'id' => 12 })
    assert_equal [0, 0], [ActiveRecord::Base.opened, ActiveRecord::Base.removed]
  end

  def test_first_login_is_fenced_by_authoritative_opt_in_even_with_zero_native_rows
    hash = { 'provider' => 'openid_connect', 'uid' => 'stable-subject' }
    Wasalx::Client.response = { 'enabled' => true, 'native_user_id' => nil }
    assert_raises(Authorization::Provider::AccountError) { Authorization.create_from_hash(hash) }
    assert_equal 0, Authorization.created
    Wasalx::Client.response = { 'enabled' => true, 'native_user_id' => '12' }
    assert_raises(Authorization::Provider::AccountError) { Authorization.create_from_hash(hash) }
    Authorization.record = OpenStruct.new(user_id: 12)
    assert_equal Authorization.record, Authorization.create_from_hash(hash)
    assert_raises(Authorization::Provider::AccountError) { Authorization.create_from_hash(hash, OpenStruct.new(id: 13)) }
    Wasalx::Client.response = Wasalx::Client::RequestFailed.new
    assert_raises(Authorization::Provider::AccountError) { Authorization.create_from_hash(hash) }
    Wasalx::Client.response = { 'enabled' => false }
    Authorization.record = nil
    assert_equal :legacy_created, Authorization.create_from_hash(hash)
    assert_equal 1, Authorization.created
  end

  def test_initializer_guards_direct_and_included_event_senders
    sender = Module.new do
      def websocket_send(_client_id, _data); end
    end
    direct = Class.new do
      def websocket_send(_client_id, _data); end
    end
    included = Class.new { include sender }
    absent = Class.new
    [direct, included, absent].each { |event_base| prepare_legacy_transports(event_base, Class.new) }

    guard = Wasalx::MembershipAccess::LegacyDirectTransport
    assert_equal guard, direct.instance_method(:websocket_send).owner
    assert_equal guard, included.instance_method(:websocket_send).owner
    refute_respond_to absent.new, :websocket_send
  end

  def test_native_legacy_transports_deny_queued_private_delivery_after_session_storage_is_destroyed
    skip 'Native source runs in the pinned image compatibility gate' unless ENV['WASALX_TEST_NATIVE_ROOT']
    prepare_legacy_transports(Sessions::Event::Base, WebsocketServer)
    WasalxMembership.records[12] = @membership
    deliveries = []
    closes = []
    socket = Object.new
    socket.define_singleton_method(:send) { |data| deliveries << data }
    socket.define_singleton_method(:close_websocket) { closes << true }
    senders = [WebsocketServer]
    event_sender = Sessions::Event::Base.allocate
    senders << event_sender if event_sender.respond_to?(:websocket_send)
    senders.each do |sender|
      clients = { 'staff' => { session: { 'id' => 12, Wasalx::SessionAssurance::REFERENCE => 'native-session' }, websocket: socket } }
      sender.instance_variable_set(:@clients, clients)
      sender.instance_variable_set(:@options, {})
      Sessions.records['staff'] = { user: { 'id' => 12, Wasalx::SessionAssurance::REFERENCE => 'native-session' } }
      before = deliveries.length
      sender.websocket_send('staff', { ticket: 'allowed before removal' })
      assert_equal before + 1, deliveries.length
      before = deliveries.length
      Sessions.records.delete('staff')
      @membership.revision += 1 # Including a now-ready re-add must not revive the old socket.
      sender.websocket_send('staff', { ticket: 'queued before removal' })
      assert_equal before, deliveries.length
      assert_empty clients
      clients['public'] = { websocket: socket }
      sender.websocket_send('public', { event: 'protocol handshake' })
      assert_equal before + 1, deliveries.length
    end
    assert_equal Array.new(senders.length, true), closes
  end

  def test_legacy_cookie_login_binds_only_the_native_accepted_session
    transport = Class.new do
      def self.create(_id, data, _meta)
        data
      end

      singleton_class.prepend(Wasalx::SessionAssurance::LegacySession)
    end
    event = Class.new do
      attr_accessor :cookie_session, :accepted_user

      def initialize(transport)
        @transport = transport
        @payload = { 'session_id' => 'owner-a' }
      end

      def run
        user = session_user(session_from_cookie)
        data = user ? { 'id' => user.id } : {}
        @transport.create('socket', data, { type: 'websocket' })
      end

      private

      def session_from_cookie
        cookie_session
      end

      def session_user(_session)
        accepted_user
      end

      prepend Wasalx::SessionAssurance::LegacyLogin
    end.new(transport)

    assert_empty event.run
    assert_nil Thread.current[:wasalx_native_login]
    event.cookie_session = OpenStruct.new(session_id: 'private-cookie', data: { 'user_id' => @user.id })
    assert_empty event.run
    event.accepted_user = @user
    assert_equal 'private-cookie', event.run[Wasalx::SessionAssurance::REFERENCE]
    assert_nil Thread.current[:wasalx_native_login]
  end

  def test_native_legacy_dispatch_preserves_positional_and_keyword_calls
    reference = Wasalx::SessionAssurance::REFERENCE
    session = { 'id' => 12, reference => 'native-session' }
    Sessions.records['socket'] = { user: session }
    positional = Class.new do
      def run(params)
        [params[:event], params[:client_id], params[:session]]
      end

      prepend Wasalx::MembershipAccess::LegacyEvents
    end.new
    keyword = Class.new do
      def run(event:, client_id: nil, session: nil)
        [event, client_id, session]
      end

      prepend Wasalx::MembershipAccess::LegacyEvents
    end.new

    params = { event: 'ping', client_id: 'socket', session: session }
    assert_equal ['ping', 'socket', session], positional.run(params)
    assert_equal ['ping', 'socket', session], keyword.run(**params)
    Sessions.records.delete('socket')
    rejected = { event: 'error', data: { state: 'no_session' } }
    assert_equal rejected, positional.run(params)
    assert_equal rejected, keyword.run(**params)
    assert_equal ['ping', 'public', {}], positional.run({ event: 'ping', client_id: 'public', session: {} })
    assert_equal ['ping', 'public', nil], keyword.run(event: 'ping', client_id: 'public')
    assert_equal rejected, positional.run({ event: 'ping' })
    assert_equal rejected, keyword.run(event: 'ping')
    assert_equal rejected, keyword.run(event: 'ping', client_id: nil)
    assert_equal rejected, positional.run(nil)
  end

  def test_legacy_and_service_accounts_do_not_depend_on_membership_network_calls
    Wasalx::Client.response = Wasalx::Client::RequestFailed.new
    assert Wasalx::MembershipAccess.allowed?(@user)
    assert_empty Wasalx::Client.calls
  end

  def test_native_role_drift_is_denied_without_modifying_independent_group_grants
    WasalxMembership.records[12] = @membership
    User.record = OpenStruct.new(id: 12, active: true,
                                 roles: [OpenStruct.new(name: 'Agent'), OpenStruct.new(name: 'Admin')])
    refute Wasalx::MembershipAccess.allowed?(@user)
    User.record.roles = []
    refute Wasalx::MembershipAccess.allowed?(@user)
    assert_empty Wasalx::Client.calls
  end

  def test_managed_access_uses_immutable_portal_identity_native_id_and_current_revision
    WasalxMembership.records[12] = @membership
    assert Wasalx::MembershipAccess.allowed?(@user)
    identity = { user_id: @membership.portal_user_id, native_user_id: '12', revision: 4 }
    assert_equal ['/internal/v1/zammad/membership/check', identity, 'zammad:membership'], Wasalx::Client.calls.last
    Wasalx::Client.response = { 'allowed' => false }
    refute Wasalx::MembershipAccess.allowed?(@user)
    Wasalx::Client.response = Wasalx::Client::RequestFailed.new
    refute Wasalx::MembershipAccess.allowed?(@user)
  end

  def test_inactive_removed_and_auditor_accounts_deny_without_network_or_stale_cache
    WasalxMembership.records[12] = @membership
    @user.active = false
    refute Wasalx::MembershipAccess.allowed?(@user)
    @user.active = true
    %w[SUSPENDED REMOVED].each do |state|
      @membership.member_state = state
      refute Wasalx::MembershipAccess.allowed?(@user)
    end
    @membership.member_state = 'ACTIVE'
    @membership.portal_role = 'auditor'
    refute Wasalx::MembershipAccess.allowed?(@user)
    assert_empty Wasalx::Client.calls
  end

  def test_http_authentication_and_modern_socket_data_are_fenced_before_native_execution
    WasalxMembership.records[12] = @membership
    Wasalx::Client.response = { 'allowed' => false }
    controller = Class.new do
      def session; OpenStruct.new(id: nil); end

      def authentication_check_prerequesits(_user, _auth_type)
        raise 'native authentication must not be reached'
      end
      prepend Wasalx::MembershipAccess::Authentication
    end.new
    assert_raises(Exceptions::NotAuthorized) { controller.send(:authentication_check_prerequesits, @user, 'session') }
    channel = Class.new do
      attr_accessor :current_user, :connection

      def transmit(_data, **_options); raise 'private data must not be transmitted'; end
      def execute(_data); raise 'stale session must not execute'; end
      prepend Wasalx::MembershipAccess::CableChannel
    end.new
    closed = []
    channel.current_user = @user
    channel.connection = Object.new
    channel.connection.define_singleton_method(:wasalx_membership_revision) { 4 }
    channel.connection.define_singleton_method(:wasalx_session_reference) { 'retired-session' }
    channel.connection.define_singleton_method(:close) { |reconnect:| closed << reconnect }
    channel.execute({})
    channel.transmit({ ticket: 'private' })
    assert_equal [false, false], closed
    # The server's current projection is ready again, but the old socket retains
    # its pre-downgrade/pre-suspension UserContext and must never regain authority.
    Wasalx::Client.response = { 'allowed' => true }
    @membership.revision = 5
    channel.execute({})
    channel.transmit({ ticket: 'private' })
    @membership.revision = 7
    channel.transmit({ ticket: 'private after re-add' })
    assert_equal [false, false, false, false, false], closed
  end

  def test_identity_request_rejects_foreign_tenant_or_instance_and_invalid_provenance
    ENV['WASALX_TENANT_ID'] = '10000000-0000-4000-8000-000000000001'
    ENV['WASALX_ZAMMAD_INSTANCE_ID'] = '11000000-0000-4000-8000-000000000001'
    payload = { 'action' => 'APPLY', 'tenant_id' => ENV['WASALX_TENANT_ID'],
                'instance_id' => ENV['WASALX_ZAMMAD_INSTANCE_ID'], 'user_id' => @membership.portal_user_id,
                'subject' => 'stable-subject', 'email' => 'staff@example.test', 'name' => 'Staff Member',
                'role' => 'agent', 'state' => 'ACTIVE', 'revision' => 4,
                'native_user_id' => nil, 'adopt_user_id' => nil }
    Wasalx::MembershipProjection.validate!(payload)
    { 'tenant_id' => '20000000-0000-4000-8000-000000000002',
      'instance_id' => '22000000-0000-4000-8000-000000000002',
      'revision' => 0, 'subject' => "subject\n", 'email' => 'Staff@example.test', 'role' => 'admin',
      'native_user_id' => '0' }.each do |key, value|
      assert_raises(ArgumentError) { Wasalx::MembershipProjection.validate!(payload.merge(key => value)) }
    end
    assert_raises(ArgumentError) { Wasalx::MembershipProjection.validate!(payload.merge('unknown' => true)) }
  end

  private

  def prepare_legacy_transports(event_base, websocket_server)
    scope = Module.new
    config = Object.new
    config.define_singleton_method(:to_prepare) { |&prepare| prepare.call }
    rails = OpenStruct.new(root: Pathname.new(MEMBERSHIP_PACKAGE_ROOT), application: OpenStruct.new(config: config))
    scope.const_set(:Rails, rails)
    scope.const_set(:WebsocketServer, websocket_server)
    models = %i[
      UploadCacheCleanupJob Ticket Taskbar User ApplicationController GraphqlChannel
      Authorization SessionsController Token Sessions
    ]
    models.each { |name| scope.const_set(name, Class.new) }
    action_dispatch = scope.const_set(:ActionDispatch, Module.new)
    action_dispatch.const_set(:Session, Module.new).const_set(:ActiveRecordStore, Class.new)
    scope.const_set(:ApplicationCable, Module.new).const_set(:Connection, Class.new)
    scope.const_set(:Auth, Module.new).const_set(:User, Class.new)
    omni_auth = scope.const_set(:OmniAuth, Module.new)
    omni_auth.const_set(:Strategies, Module.new).const_set(:OidcDatabase, Class.new)
    scope::Sessions.const_set(:Event, Class.new)
    scope::Sessions::Event.const_set(:Base, event_base)
    scope::Sessions::Event.const_set(:Login, Class.new)
    scope::Ticket.const_set(:Article, Class.new)
    scope::Ticket::Article.const_set(:EnqueueCommunicateWasalxJob, Module.new)
    scope::Ticket::Article.const_set(:NormalizeWasalxMessageId, Module.new)
    scope::Ticket.const_set(:EnqueueWasalxTicketStateJob, Module.new)
    scope::Ticket.const_set(:RespectsWasalxAvailability, Module.new)
    scope::Taskbar.const_set(:EnqueueWasalxDirectTicketReadJob, Module.new)
    scope::User.const_set(:TwoFactorPreference, Class.new)

    # Keep unrelated session concerns from mutating the shared test modules.
    addon_scope = scope.const_set(:Wasalx, Module.new { include Wasalx })
    refresh = addon_scope.const_set(:SessionRefresh, Module.new do
      def self.protect_models!; end
    end)
    refresh.const_set(:Store, Module.new)
    assurance = addon_scope.const_set(:SessionAssurance, Module.new { include Wasalx::SessionAssurance })
    assurance.const_set(:OidcVerification, Module.new)

    load File.join(MEMBERSHIP_PACKAGE_ROOT, 'config/initializers/wasalx.rb'), scope
  end
end
