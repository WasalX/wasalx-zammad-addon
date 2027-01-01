# SPDX-License-Identifier: AGPL-3.0-only

# Copyright (c) 2026 WasalX
require 'time'

# Captures actual state transitions during their update and projects them only
# after commit. Original state/time/key survive later native contact saves; the
# committed article barrier is captured when the transaction finishes.
module Ticket::EnqueueWasalxTicketStateJob
  extend ActiveSupport::Concern

  included do
    after_update :ticket_enqueue_wasalx_ticket_state_job
  end

  private

  def ticket_enqueue_wasalx_ticket_state_job
    return true if Setting.get('import_mode')
    unless saved_change_to_state_id?
      wasalx_invalidate_rating if previous_changes.keys.intersect?(%w[customer_id wasalx_connection_id wasalx_group_id])
      return true
    end

    state = Ticket::State.lookup(id: state_id)
    return true if state.nil?

    state_type = Ticket::StateType.lookup(id: state.state_type_id)
    return true if state_type.nil?

    customer_command_id = @wasalx_customer_close_command_id
    transition_time = updated_at.utc.iso8601(6)
    idempotency_key = "ticket-state:#{id}:#{state_id}:#{transition_time}"
    payload = {
      'tenant_id' => ENV.fetch('WASALX_TENANT_ID'),
      'ticket_id' => id,
      'ticket_number' => number.to_s,
      'state_id' => state.id,
      'state_name' => state.name.to_s,
      'state_type_name' => state_type.name.to_s,
      'transitioned_at' => transition_time,
      'idempotency_key' => idempotency_key
    }
    rating_id = wasalx_rating_transition(state_type, idempotency_key, customer_command_id)
    payload['rating_request_id'] = rating_id if rating_id
    # A reply may save another instance of this Ticket in the same transaction.
    # Public transaction callbacks preserve this actual transition independently
    # of Active Record's final model-instance selection and discard it on rollback.
    transaction = self.class.current_transaction
    raise ArgumentError, 'WasalX ticket state requires an active transaction' unless transaction.open?

    transaction.after_commit do
      next unless self.class.exists?(id: payload['ticket_id'], state_id: payload['state_id'])

      minutes = Wasalx::PortalRating.delay_minutes(payload['rating_request_id'])
      job = minutes.positive? ? WasalxTicketStateJob.set(wait: minutes.minutes) : WasalxTicketStateJob
      job.perform_later(payload.merge(
        'pending_article_ids' => wasalx_pending_close_articles(state, state_type)
      ).merge(customer_command_id ? { 'customer_close_receipt' => wasalx_customer_close_receipt(customer_command_id, payload) } : {}))
    end
    true
  end

  # A close confirmed by the customer has its own fenced exchange and is never asked.
  def wasalx_rating_transition(state_type, close_key, customer_command_id)
    closed = state_type.name.to_s == 'closed'
    previous = Ticket::State.lookup(id: state_id_before_last_save)
    already = closed && previous && Ticket::StateType.lookup(id: previous.state_type_id)&.name.to_s == 'closed'
    return if already && state_id_before_last_save == state_id
    return wasalx_invalidate_rating if !closed || already || customer_command_id

    Wasalx::PortalRating.state_changed(self, closed: true, close_key: close_key)
  end

  # Persist EXPIRED inside the update, then wake the committed article even
  # when a later transition supersedes the lifecycle projection callback.
  def wasalx_invalidate_rating
    article_id = Wasalx::PortalRating.state_changed(self, closed: false, close_key: nil)
    self.class.current_transaction.after_commit { CommunicateWasalxJob.perform_later(article_id) } if article_id
    nil
  end

  def wasalx_customer_close_receipt(command_id, payload)
    article = Ticket::Article.find_by(wasalx_operation_key: "direct-customer-close:#{command_id}")
    p = article&.preferences || {}
    raise ArgumentError, 'Customer close receipt is unavailable' unless article && article.ticket_id == payload['ticket_id'] && article.internal == true &&
      Ticket::Article::Sender.lookup(id: article.sender_id)&.name == 'System' && p['wasalx_customer_close_command_id'] == command_id &&
      p['wasalx_customer_close_closed_at'] == payload['transitioned_at']
    { 'state' => 'SUCCEEDED', 'command_id' => command_id, 'ticket_id' => payload['ticket_id'].to_s, 'article_id' => article.id.to_s,
      'request_sha256' => p.fetch('wasalx_customer_close_request_sha256'), 'closed_at' => p.fetch('wasalx_customer_close_closed_at'),
      'customer_id' => p.fetch('wasalx_customer_close_customer_id'), 'human_ownership_epoch' => p.fetch('wasalx_customer_close_epoch'),
      'conversation_fencing_token' => p.fetch('wasalx_customer_close_fence') }
  end

  def wasalx_pending_close_articles(state, state_type)
    return [] unless state_type.name.to_s.downcase == 'closed' || %w[closed resolved].include?(state.name.to_s.downcase)

    # The native save creates its reply after updating the ticket, in the same
    # transaction. At transaction commit both are visible. Capture fixed IDs,
    # not a timestamp cutoff, so retries never absorb unrelated later replies.
    # Message bodies can be large and are not needed here.
    outbound = Ticket::Article.where(
      ticket_id: id, internal: false, type_id: Ticket::Article::Type.lookup(name: 'wasalx group message')&.id,
      sender_id: Ticket::Article::Sender.lookup(name: 'Agent')&.id
    ).select(:id, :ticket_id, :internal, :type_id, :sender_id, :subject, :preferences)
    outbound.find_each.filter_map do |article|
      next unless article.wasalx_agent_outbound?

      preferences = article.preferences || {}
      next if preferences['wasalx_imported'] == true

      delivery_id = preferences['wasalx_delivery_id'] || preferences[:wasalx_delivery_id]
      article.id if delivery_id.to_s.strip.empty?
    end
  end
end
