# SPDX-License-Identifier: AGPL-3.0-only

# Copyright (c) 2026 WasalX
class WasalxTicketStateJob < ApplicationJob
  TERMINAL_FAILURE_CODE = 'WX-TICKET-STATE-TERMINAL'
  TERMINAL_FAILURE_MESSAGE_KEY = 'wasalx.ticket_state.terminal_failure_note'

  # About six hours, so a longer outage or a delivery awaiting review does not lose the change.
  retry_on Wasalx::Client::TemporaryRequestFailed, attempts: 28, wait: lambda { |executions|
    [executions * executions * 30.seconds, 15.minutes].min
  } do |job|
    job.send(:record_retry_exhaustion)
  end

  def perform(payload)
    normalized = payload.to_h.transform_keys(&:to_sym)
    # This native-only barrier is excluded from the stable API fingerprint.
    # Waiting never sends a message or changes the original close timestamp.
    # The rating question goes out first, while this conversation still accepts a normal reply.
    expired = normalized.delete(:expired_rating_article_id)
    rating = normalized.delete(:rating_request_id)
    pending = Array(normalized.delete(:pending_article_ids)) + [rating && Wasalx::PortalRating.ask(rating)].compact
    pending.each do |article_id|
      article = Ticket::Article.find_by(id: article_id)
      preferences = article&.preferences || {}
      delivery_id = preferences['wasalx_delivery_id'] || preferences[:wasalx_delivery_id]
      # An expired survey without a native intent has no admission to wait for.
      # Keep the existing barrier for every ordinary reply, including failures.
      if preferences['wasalx_delivery_state'] == 'FAILED_TERMINAL' && delivery_id.to_s.empty? &&
         preferences['wasalx_native_reply_intent_id'].to_s.empty? &&
         WasalxRatingRequest.find_by(article_id: article_id)&.ticket_id.to_s == normalized[:ticket_id].to_s
        next
      end
      unless article && article.ticket_id.to_s == normalized[:ticket_id].to_s &&
             article.wasalx_agent_outbound? && !delivery_id.to_s.strip.empty?
        raise Wasalx::Client::TemporaryRequestFailed, 'WasalX reply admission is pending'
      end
    end
    response = Wasalx::Client.post(
      '/internal/v1/zammad/ticket-state',
      normalized,
      scope: 'zammad:ticket-state'
    )
    if response['state'] == 'BLOCKED_EFFECTS'
      raise Wasalx::Client::TemporaryRequestFailed, 'WasalX ticket closure is waiting for delivery settlement'
    end
    if expired && %w[APPLIED IGNORED_STALE NO_CORRELATION].include?(response['state'])
      Wasalx::RatingWindow.reopen_projected(expired, normalized)
    end
    response
  end

  private

  # Without a note nobody would learn that WasalX still shows the previous state.
  def record_retry_exhaustion
    input = arguments.first.to_h.transform_keys(&:to_s)
    logger.error("event=wasalx_ticket_state_retry_exhausted job_id=#{job_id} ticket_id=#{input['ticket_id'].to_i}")
    ticket = Ticket.find_by(id: input['ticket_id'])
    # Email tickets have no WhatsApp conversation, and a later change has its own job.
    return if ticket.nil? || ticket.wasalx_connection_id.to_s.empty? || ticket.state_id != input['state_id']

    Ticket::Article.create!(
      ticket_id: ticket.id, content_type: 'text/plain', internal: true,
      body: "#{Wasalx::AddonMessage.translate(TERMINAL_FAILURE_MESSAGE_KEY)} (#{TERMINAL_FAILURE_CODE})",
      sender: Ticket::Article::Sender.find_by(name: 'System'), type: Ticket::Article::Type.find_by(name: 'note'),
      preferences: { wasalx_ticket_state_failure: true }, updated_by_id: 1, created_by_id: 1
    )
  end
end
