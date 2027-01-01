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

    def close_identity(request, ticket)
      match = /\Aticket-state:([1-9]\d*):([1-9]\d*):(.+)\z/.match(request.close_key)
      raise ArgumentError unless match && request.ticket_id == ticket.id && match[1] == ticket.id.to_s

      closed = match[3]
      raise ArgumentError if timestamp(closed, 6) > Time.now

      [match[2], { 'version' => 1, 'closed_at' => closed }]
    end

    def preview(request, ticket)
      state, preview = close_identity(request, ticket)
      raise ArgumentError unless state == ticket.state_id.to_s

      preview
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

    # Only a reserved question needs its original routing for terminal
    # settlement. These values come from the locked article creation, never
    # from a later customer, agent request or replacement ticket route.
    def snapshot(rating, ticket, article)
      window = rating.except('closed_at').merge('destination_sha256' => destination(ticket))
      intent = (article.preferences || {})['wasalx_native_reply_intent_id']
      if intent
        window['reservation'] = { 'connection_id' => ticket.wasalx_connection_id, 'group_id' => ticket.wasalx_group_id,
                                  'actor_id' => article.created_by_id, 'intent_id' => intent }
      end
      window
    end

    # The article index also identifies pre-upgrade questions. A missing
    # deadline is never permission to retry them as ordinary agent replies.
    def for_delivery(article, ticket)
      request = WasalxRatingRequest.find_by(article_id: article.id)
      return {} unless request

      # Serialize the decision with native updates through the outbound POST.
      # In particular an intervening reopen may already have been superseded.
      ticket.with_lock do
        request.reload
        window = request.delivery_window
        raise ArgumentError unless window.is_a?(Hash) && request.article_id == article.id && article.ticket_id == ticket.id

        state, original = close_identity(request, ticket)
        rating = proof(original, window)
        intent = (article.preferences || {})['wasalx_native_reply_intent_id']
        reservation = window['reservation']
        validate_reservation!(reservation, intent, article) if reservation || intent

        if request.state == 'ASKED' && state == ticket.state_id.to_s && current_destination?(window, ticket)
          require_open!(rating) unless intent
          next { rating: rating }
        end

        # Invalidation sticks even if the customer is changed back between
        # attempts. The platform can only settle or replay this reservation.
        raise ArgumentError unless reservation && %w[ASKED EXPIRED].include?(request.state)

        request.update!(state: 'EXPIRED') if request.state == 'ASKED'
        { rating: rating, rating_invalidated: true, connection_id: reservation.fetch('connection_id'),
          group_id: reservation.fetch('group_id') }
      end
    end

    def current_destination?(window, ticket)
      ticket.wasalx_bot_conversation.to_s == 'true' && ticket.wasalx_bot_state == 'HUMAN' &&
        ticket.customer_id && ticket.wasalx_connection_id.present? && ticket.wasalx_group_id.present? &&
        window['destination_sha256'] == destination(ticket)
    end

    def validate_reservation!(reservation, intent, article)
      raise ArgumentError unless reservation.is_a?(Hash) && intent.is_a?(String) && !intent.empty? &&
                                 reservation['intent_id'] == intent && reservation['actor_id'] == article.created_by_id &&
                                 reservation['connection_id'].is_a?(String) && reservation['connection_id'].present? &&
                                 reservation['group_id'].is_a?(String) && reservation['group_id'].present?
    end
  end
end
