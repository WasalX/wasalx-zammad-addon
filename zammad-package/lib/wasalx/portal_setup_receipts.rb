# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
require 'digest'
require 'json'
require 'openssl'
require_relative 'portal_team_administration'

module Wasalx
  # Shared base for versioned, idempotent workspace setup writes and conversation detail writes.
  class PortalSetupAdministration
    # The portal controller already renders the team conflict as a workspace conflict.
    class Conflict < PortalTeamAdministration::Conflict; end

    def initialize(actor:, envelope:, authorizer:)
      @actor, @envelope, @authorizer = actor, envelope, authorizer
      @input = envelope.fetch('input')
      @kind = envelope.fetch('operation')
    end

    private

    # Runs a registered setup write once. The block returns the ID of the changed row.
    def setup_write!(allowed)
      keys!(%w[operation_id] + allowed)
      operation = uuid!(@input['operation_id'])
      digest = ServiceIdentity.digest({ operation: @kind, input: @input })
      Transaction.execute do
        lock!("portal-admin:#{operation}")
        authorize_setup!(@kind)
        if (row = setup_receipt!(operation, @kind))
          raise Conflict unless row.request_sha256 == digest && row.result['state'] == 'APPLIED'
          next row.result
        end
        # One writer per area keeps name checks and limits exact.
        lock!("portal-setup:#{self.class.name}")
        result = { state: 'APPLIED', id: yield.to_s }
        record_setup!(operation, @kind, digest, result)
        result
      end
    end

    def authorize_setup!(kind)
      fresh = @authorizer.call
      raise Exceptions::Forbidden unless fresh && fresh.id == @actor.id
      @actor = fresh.reload
      rule = PortalSetupReceipts::KINDS.fetch(kind)
      @actor.permissions!(rule[:permission]) if rule[:permission]
      return unless rule[:portal_role]
      member = WasalxMembership.find_by(portal_user_id: @envelope['actor']['user_id'])
      raise Exceptions::Forbidden unless member&.portal_role == rule[:portal_role]
    end

    def setup_receipt!(operation, kind)
      row = WasalxAdminOperation.find_by(operation_id: operation)
      return unless row
      raise Conflict unless row.portal_user_id == @envelope['actor']['user_id'] && row.native_user_id == @actor.id && row.kind == kind
      row
    end

    def record_setup!(operation, kind, digest, result)
      WasalxAdminOperation.create!(operation_id: operation, portal_user_id: @envelope['actor']['user_id'], native_user_id: @actor.id,
        kind: kind, target_id: result[:id], request_sha256: digest, result: result)
    end

    # Runs a conversation write once. RECEIPT reads and cancels the same rows, so the lock key must match the controller.
    def ticket_write!(allowed)
      keys!(%w[operation_id ticket_id] + allowed)
      operation = uuid!(@input['operation_id'])
      ticket = ticket!(write: true)
      digest = ServiceIdentity.digest({ operation: @kind, input: @input })
      Transaction.execute do
        lock!(operation)
        row = WasalxTicketOperation.find_by(operation_id: operation)
        if row
          raise Conflict unless row.portal_user_id == @envelope['actor']['user_id'] && row.native_user_id == @actor.id &&
            row.ticket_id == ticket.id && row.kind == @kind && row.request_sha256 == digest
        else
          ticket.lock!
          raise Exceptions::Forbidden unless TicketPolicy.new(@actor, ticket).agent_update_access?
          yield ticket
          # Receipts outlive the ticket, so they hold no tag or field content.
          row = WasalxTicketOperation.create!(operation_id: operation, portal_user_id: @envelope['actor']['user_id'],
            native_user_id: @actor.id, ticket_id: ticket.id, kind: @kind, request_sha256: digest,
            result: { state: 'APPLIED', ticket_id: ticket.id.to_s, operation_id: operation })
        end
        row.result.transform_keys(&:to_sym)
      end
    end

    def ticket!(write: false)
      ticket = Ticket.find(id!(@input['ticket_id']))
      policy = TicketPolicy.new(@actor, ticket)
      raise Exceptions::Forbidden unless write ? policy.agent_update_access? : policy.agent_read_access?
      ticket
    end

    def lock!(key)
      ActiveRecord::Base.connection.execute("SELECT pg_advisory_xact_lock(#{Digest::SHA256.hexdigest(key)[0, 15].to_i(16)})")
    end

    def page(scope, maximum)
      limit = @input.fetch('limit', maximum)
      raise ArgumentError unless limit.is_a?(Integer) && (1..maximum).cover?(limit)
      scope = scope.where('id > ?', id!(@input['cursor'])) if @input['cursor']
      rows = scope.reorder(id: :asc).limit(limit + 1).to_a
      [rows.first(limit), rows.length > limit ? rows[limit - 1].id.to_s : nil]
    end

    def digest_version(value)
      OpenSSL::HMAC.hexdigest('SHA256', ENV.fetch('WASALX_SERVICE_JWT_SECRET'), JSON.generate(value))
    end

    def keys!(allowed)
      raise ArgumentError unless @input.is_a?(Hash) && (@input.keys - allowed).empty?
    end

    def id!(value)
      raise ArgumentError unless value.is_a?(String) && value.match?(/\A[1-9][0-9]{0,15}\z/)
      value.to_i
    end

    def uuid!(value)
      raise ArgumentError unless value.is_a?(String) && PortalDelegation::UUID.match?(value)
      value.downcase
    end

    def text!(value, maximum, blank: false)
      raise ArgumentError unless value.is_a?(String) && value.length <= maximum && (blank || !value.strip.empty?) && !value.match?(/[[:cntrl:]]/)
      value.strip
    end

    def flag!(value)
      raise ArgumentError unless [true, false].include?(value)
      value
    end
  end

  # SETUP_RECEIPT looks up, or fences, the outcome of any registered setup write.
  class PortalSetupReceipts < PortalSetupAdministration
    KINDS = {}

    # An area registers its writes once: PortalSetupReceipts.register(WRITES, permission: 'admin.example')
    # An area without a native permission names the portal role that owns it instead.
    def self.register(kinds, permission: nil, portal_role: nil, privileged: true)
      raise ArgumentError unless permission || portal_role
      kinds.each { |kind| KINDS[kind] = { permission: permission, portal_role: portal_role, privileged: privileged }.freeze }
    end

    # Whether the platform must confirm recent strong authentication before this request.
    def self.privileged?(operation, input)
      kind = operation == 'SETUP_RECEIPT' && input['cancel_if_missing'] == true ? input['kind'] : operation
      KINDS.dig(kind, :privileged) == true
    end

    def call
      keys!(%w[operation_id kind cancel_if_missing])
      operation = uuid!(@input['operation_id'])
      kind = @input['kind']
      raise ArgumentError unless KINDS.key?(kind)
      cancel = flag!(@input.fetch('cancel_if_missing', false))
      Transaction.execute do
        lock!("portal-admin:#{operation}")
        authorize_setup!(kind)
        if (row = setup_receipt!(operation, kind))
          next row.result
        end
        next({ state: 'UNKNOWN' }) unless cancel
        # A durable tombstone rejects a delayed original request.
        result = { state: 'CANCELLED' }
        record_setup!(operation, kind, nil, result)
        result
      end
    end
  end
end
