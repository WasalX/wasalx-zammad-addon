# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

require 'digest'
require 'json'
require 'time'

module Wasalx
  # The platform owns the provider clock and policy. The help desk can reject
  # stale proof but must never generate, refresh or round the deadline.
  module RatingWindow
    module_function

    def destination(ticket)
      raise ArgumentError unless ticket.customer_id && ticket.wasalx_connection_id.present? && ticket.wasalx_group_id.present?

      Digest::SHA256.hexdigest(JSON.generate([ticket.id, ticket.customer_id, ticket.wasalx_connection_id, ticket.wasalx_group_id]))
    end

    def timestamp(value, precision)
      raise ArgumentError unless value.is_a?(String) && value.bytesize == 21 + precision

      instant = Time.iso8601(value)
      raise ArgumentError unless instant.utc.iso8601(precision) == value

      instant
    end

    def preview(request, ticket, reopened: false)
      match = /\Aticket-state:([1-9]\d*):([1-9]\d*):(.+)\z/.match(request.close_key)
      raise ArgumentError unless match && request.ticket_id == ticket.id && match[1] == ticket.id.to_s
      raise ArgumentError unless reopened || match[2] == ticket.state_id.to_s

      closed = match[3]
      raise ArgumentError if timestamp(closed, 6) > Time.now

      { 'version' => 1, 'closed_at' => closed }
    end

    def proof(preview, response)
      raise ArgumentError unless response.is_a?(Hash) && response['version'].eql?(preview.fetch('version'))

      expiry = timestamp(response['expires_at'], 3)
      closed = timestamp(preview.fetch('closed_at'), 6)
      raise ArgumentError unless expiry > closed && expiry <= closed + 86_400

      preview.merge('expires_at' => response.fetch('expires_at'))
    end

    def require_open!(rating)
      raise ArgumentError unless timestamp(rating.fetch('expires_at'), 3) > Time.now
    end

    # A reopen may win the race with the communication job. Only a committed,
    # newer platform event proves admission can no longer queue the question.
    def reopen_projected(article_id, transition)
      request = WasalxRatingRequest.find_by(article_id: article_id)
      return unless request&.state == 'EXPIRED' && request.ticket_id.to_s == transition[:ticket_id].to_s
      return unless request.delivery_window.is_a?(Hash)

      article = Ticket::Article.find_by(id: article_id)
      preferences = article&.preferences || {}
      return if preferences['wasalx_native_reply_intent_id'].to_s.empty? || !preferences['wasalx_delivery_id'].to_s.empty?

      request.update!(delivery_window: request.delivery_window.merge('reopened_at' => transition.fetch(:transitioned_at)))
      CommunicateWasalxJob.perform_later(article_id)
    end

    # The unique article index also identifies questions committed before this
    # contract. A missing deadline on such a row is never an ordinary reply.
    def for_delivery(article, ticket)
      request = WasalxRatingRequest.find_by(article_id: article.id)
      return unless request

      # The delivery transaction has just updated the ticket status. Refresh
      # the instance loaded before the article lock to see a concurrent reopen.
      ticket.reload
      window = request.delivery_window
      raise ArgumentError unless window.is_a?(Hash) && window['destination_sha256'] == destination(ticket)

      intent = !(article.preferences || {})['wasalx_native_reply_intent_id'].to_s.empty?
      reopened = request.state == 'EXPIRED' && intent
      rating = proof(preview(request, ticket, reopened: reopened), window)
      if reopened
        # Never send the stale question while its reopen is still in flight.
        raise Wasalx::Client::TemporaryRequestFailed, 'Rating reopen pending' unless window['reopened_at']
        raise ArgumentError unless timestamp(window['reopened_at'], 6) > timestamp(rating.fetch('closed_at'), 6)
      else
        raise ArgumentError unless request.state == 'ASKED' &&
                                   ticket.wasalx_bot_conversation.to_s == 'true' && ticket.wasalx_bot_state == 'HUMAN'
        # Even after expiry a committed native intent needs a terminal receipt.
        require_open!(rating) unless intent
      end
      rating
    end
  end
end
