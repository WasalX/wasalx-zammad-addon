# SPDX-License-Identifier: AGPL-3.0-only
require 'digest'
# Copyright (c) 2026 WasalX
require 'json'
require 'time'
require_relative 'portal_setup_receipts'
require_relative 'rating_window'

module Wasalx
  # Settings, the one question after a private WhatsApp case closes, and its answer.
  class PortalRating
    class Conflict < StandardError; end

    RATING_WRITES = %w[RATING_SAVE].freeze
    PortalSetupReceipts.register(RATING_WRITES, portal_role: 'tenant_owner')
    READ_ROLES = %w[tenant_owner tenant_admin supervisor].freeze
    MAXIMUM_DELAY_MINUTES = 60
    ANSWER_SECONDS = 24 * 60 * 60
    DEFAULTS = {
      enabled: false, question_en: 'How did we do? Reply with a number from 1 to 5.',
      question_ar: 'كيف كانت خدمتنا؟ أرسل رقمًا من 1 إلى 5.', delay_minutes: 0, team_ids: []
    }.freeze
    DIGITS = '1-5١-٥۱-۵'.freeze

    class << self
      # Accepts Latin, Arabic-Indic and Persian digits, and nothing beside the number.
      def score(text)
        digit = text.is_a?(String) && text.length <= 16 && text[/\A[[:space:]]*([#{DIGITS}])[[:space:]]*\z/, 1]
        digit ? digit.tr('١-٥۱-۵', '1-51-5').to_i : nil
      end

      # Runs inside the native state change. A savepoint keeps a rating problem
      # from ever failing or poisoning the close or reopen itself.
      def state_changed(ticket, closed:, close_key:)
        WasalxRatingRequest.transaction(requires_new: true) do
          next capture_close(ticket, close_key) if closed

          # The ticket lock serializes this with the one active question.
          asked = WasalxRatingRequest.find_by(ticket_id: ticket.id, state: 'ASKED')
          WasalxRatingRequest.where(ticket_id: ticket.id, state: %w[PENDING ASKED])
                             .update_all(state: 'EXPIRED', updated_at: Time.now.utc)
          asked&.article_id if asked&.delivery_window
        end
      rescue StandardError => e
        Rails.logger.error("event=wasalx_rating_state_failed ticket_id=#{ticket.id} error=#{e.class.name}")
        nil
      end

      # Returns the article whose durable admission must precede the lifecycle
      # projection: WhatsApp accepts a free reply only before that conversation resolves.
      def ask(request_id)
        request = WasalxRatingRequest.find_by(id: request_id)
        return unless request

        send_question(request) if request.state == 'PENDING'
        request.reload
        article = Ticket::Article.find_by(id: request.article_id) if request.state == 'ASKED'
        return unless article
        return if (article.preferences || {})['wasalx_delivery_state'] == 'FAILED_TERMINAL'

        article.id
      end

      # Called only by the authenticated worker, which has already proved that this
      # article is the last message delivered to the chat.
      def answer(ticket_id:, article_id:, connection_id:, chat_id:, message_id:, text:, received_at:)
        value = score(text)
        raise ArgumentError unless value && message_id.is_a?(String) && message_id.length.between?(1, 1024)

        received = Time.iso8601(received_at)
        fingerprint = Digest::SHA256.hexdigest(message_id)
        ticket = Ticket.find(ticket_id)
        ticket.with_lock do
          request = WasalxRatingRequest.lock.find_by(ticket_id: ticket.id, article_id: article_id)
          next false unless request && ticket.wasalx_connection_id.to_s == connection_id &&
                            ticket.wasalx_group_id.to_s == chat_id
          # A repeated delivery of the same message keeps its first result.
          next request.answer_sha256 == fingerprint if request.state == 'ANSWERED'
          next false unless request.state == 'ASKED' && closed?(ticket) &&
                            received.to_i.between?(request.asked_at.to_i, request.asked_at.to_i + ANSWER_SECONDS)

          request.update!(state: 'ANSWERED', score: value, answered_at: received, answer_sha256: fingerprint)
          true
        end
      end

      def export(ticket_id)
        WasalxRatingRequest.where(ticket_id: ticket_id).order(:id).map do |row|
          row.attributes.slice('state', 'score', 'asked_at', 'answered_at')
        end
      end

      def delay_minutes(request_id)
        request_id ? settings.fetch(:delay_minutes) : 0
      end

      def settings
        row = WasalxRatingSetting.find_by(name: 'default')
        return DEFAULTS.merge(version: '0') unless row

        DEFAULTS.keys.to_h { |key| [key, row.public_send(key)] }.merge(version: row.version.to_s)
      end

      private

      def capture_close(ticket, close_key)
        current = settings
        return unless current[:enabled] && private_chat?(ticket)
        return unless team_enabled?(current, ticket)

        WasalxRatingRequest.create!(ticket_id: ticket.id, close_key: close_key, state: 'PENDING',
                                    delivery_window: { 'destination_sha256' => RatingWindow.destination(ticket) },
                                    group_id: ticket.group_id, owner_id: ticket.owner_id,
                                    closed_by_id: ticket.updated_by_id).id
      end

      def team_enabled?(current, ticket)
        current[:team_ids].empty? || current[:team_ids].include?(ticket.group_id.to_s)
      end

      # A person still owns the chat. Bot, group and email cases are never asked.
      def private_chat?(ticket)
        ticket.wasalx_bot_conversation.to_s == 'true' && ticket.wasalx_bot_state.to_s == 'HUMAN' &&
          ticket.wasalx_connection_id.present? && ticket.wasalx_group_id.present?
      end

      def closed?(ticket)
        state = Ticket::State.lookup(id: ticket.state_id)
        state && Ticket::StateType.lookup(id: state.state_type_id)&.name == 'closed'
      end

      def send_question(request)
        ticket = Ticket.find(request.ticket_id)
        current = settings
        author = question_author(request, ticket)
        # Without an answer there is nothing to rate, and the question would become the first response.
        return skip(request) unless current[:enabled] && author && closed?(ticket) && private_chat?(ticket) &&
                                    ticket.first_response_at.present? && team_enabled?(current, ticket)

        preview = RatingWindow.preview(request, ticket)
        destination = RatingWindow.destination(ticket)
        # Pending rows from the previous package still have a signed platform
        # preview available. Never infer a deadline for a committed article.
        return skip(request) if request.delivery_window && request.delivery_window['destination_sha256'] != destination

        message = latest_customer_message(ticket)
        body = current.fetch(message&.body.to_s.match?(/\p{Arabic}/) ? :question_ar : :question_en)
        UserInfo.with_user_id(author.id) do
          response = ReplyPreview.new(actor: author).call(ticket_id: ticket.id.to_s, body: body, internal: false,
                                                           has_attachments: false, rating: preview)
          next skip(request) unless response.is_a?(Hash) && response['rating'].is_a?(Hash) && response['rating']['expires_at']

          rating = RatingWindow.proof(preview, response.fetch('rating'))
          Transaction.execute do
            ticket.lock!
            request.lock!
            next unless request.state == 'PENDING'

            # Preview ran without locks. Do not apply its result to a different
            # close, recipient, customer turn, team or settings revision.
            raise ArgumentError unless closed?(ticket) && private_chat?(ticket) && ticket.first_response_at.present?
            raise ArgumentError unless request.group_id == ticket.group_id && settings[:version] == current[:version]
            raise ArgumentError unless question_author(request, ticket)&.id == author.id
            raise ArgumentError unless RatingWindow.preview(request, ticket) == preview && RatingWindow.destination(ticket) == destination
            raise ArgumentError unless latest_customer_message(ticket)&.id == message&.id

            RatingWindow.require_open!(rating)
            store_question(request, ticket, author, body, rating, destination)
          end
        end
      rescue StandardError => e
        # Never ask later or twice. The question and its state commit together, so
        # only a request without a stored question can still be PENDING here.
        Rails.logger.warn("event=wasalx_rating_skipped request_id=#{request.id} error=#{e.class.name}")
        skip(request)
      end

      def store_question(request, ticket, author, body, rating, destination)
        article = Ticket::Article.create!(
          ticket_id: ticket.id, type: Ticket::Article::Type.lookup(name: 'wasalx group message'),
          sender: Ticket::Article::Sender.lookup(name: 'Agent'), internal: false, body: body,
          content_type: 'text/plain', created_by_id: author.id, updated_by_id: author.id
        ) { |record| record.bind_wasalx_rating!(rating) }
        window = rating.except('closed_at').merge('destination_sha256' => destination)
        request.update!(state: 'ASKED', article_id: article.id, asked_at: article.created_at, delivery_window: window)
      end

      def skip(request)
        WasalxRatingRequest.where(id: request.id, state: 'PENDING')
                           .update_all(state: 'SKIPPED', updated_at: Time.now.utc)
      end

      def question_author(request, ticket)
        [request.closed_by_id, request.owner_id].compact.uniq.each do |id|
          user = User.find_by(id: id)
          return user if user && user.id != 1 && user.active && user.permissions?('ticket.agent') &&
                         !ServiceIdentity.automation?(user) && user.group_access?(ticket.group_id, 'full') &&
                         MembershipAccess.allowed?(user)
        end
        nil
      end

      def latest_customer_message(ticket)
        Ticket::Article.where(
          ticket_id: ticket.id, internal: false, sender_id: Ticket::Article::Sender.lookup(name: 'Customer').id
        ).order(id: :desc).first
      end
    end

    def initialize(actor:, envelope:, authorizer:)
      @actor = actor
      @envelope = envelope
      @input = envelope.fetch('input')
      @authorizer = authorizer
    end

    def call
      authorize!
      case @envelope.fetch('operation')
      when 'RATING_SHOW'
        keys!([])
        self.class.settings.merge(can_manage: role == 'tenant_owner')
      when 'RATING_SAVE'
        save
      else
        raise ArgumentError
      end
    end

    private

    def role
      WasalxMembership.find_by(portal_user_id: @envelope.fetch('actor').fetch('user_id'))&.portal_role
    end

    def authorize!
      fresh = @authorizer.call
      raise Exceptions::Forbidden unless fresh && fresh.id == @actor.id

      @actor = fresh
      allowed = @envelope['operation'] == 'RATING_SAVE' ? %w[tenant_owner] : READ_ROLES
      raise Exceptions::Forbidden unless allowed.include?(role)
    end

    def keys!(expected)
      raise ArgumentError unless @input.is_a?(Hash) && @input.keys.sort == expected.sort
    end

    def question!(key)
      value = @input[key]
      raise ArgumentError unless value.is_a?(String) && value.strip.length.between?(1, 500) &&
                                 !value.match?(/[[:cntrl:]]/)

      value.strip
    end

    def attributes!
      keys!(%w[operation_id expected_version enabled question_en question_ar delay_minutes team_ids])
      teams = @input['team_ids']
      raise ArgumentError unless [true, false].include?(@input['enabled']) && @input['delay_minutes'].is_a?(Integer) &&
                                 @input['delay_minutes'].between?(0, MAXIMUM_DELAY_MINUTES) &&
                                 teams.is_a?(Array) && teams.length <= 500 && teams.uniq == teams &&
                                 teams.all? { |id| id.is_a?(String) && id.match?(/\A[1-9][0-9]{0,15}\z/) }

      { enabled: @input['enabled'], question_en: question!('question_en'), question_ar: question!('question_ar'),
        delay_minutes: @input['delay_minutes'], team_ids: teams }
    end

    def save
      attributes = attributes!
      operation = @input['operation_id']
      raise ArgumentError unless operation.is_a?(String) && PortalDelegation::UUID.match?(operation)

      operation = operation.downcase
      digest = ServiceIdentity.digest({ operation: 'RATING_SAVE', input: @input })
      Transaction.execute do
        lock!("portal-admin:#{operation}")
        authorize!
        receipt = WasalxAdminOperation.find_by(operation_id: operation)
        if receipt
          raise Conflict unless receipt.portal_user_id == @envelope['actor']['user_id'] &&
                                receipt.native_user_id == @actor.id && receipt.kind == 'RATING_SAVE' &&
                                receipt.request_sha256 == digest && receipt.result['state'] == 'APPLIED'

          next receipt.result
        end
        lock!('portal-rating-settings')
        raise Conflict unless @input['expected_version'] == self.class.settings.fetch(:version)
        # A team archived after it was chosen must not block later changes.
        raise ArgumentError unless Group.where(id: attributes[:team_ids]).count == attributes[:team_ids].length

        row = WasalxRatingSetting.find_or_initialize_by(name: 'default')
        row.assign_attributes(attributes.merge(version: @input['expected_version'].to_i + 1, updated_by_id: @actor.id))
        row.save!
        result = { state: 'APPLIED', version: row.version.to_s }
        WasalxAdminOperation.create!(operation_id: operation, portal_user_id: @envelope['actor']['user_id'],
                                     native_user_id: @actor.id, kind: 'RATING_SAVE', target_id: nil,
                                     request_sha256: digest, result: result)
        result
      end
    end

    def lock!(name)
      key = Digest::SHA256.hexdigest(name)[0, 15].to_i(16)
      WasalxAdminOperation.connection.execute("SELECT pg_advisory_xact_lock(#{key})")
    end
  end
end
