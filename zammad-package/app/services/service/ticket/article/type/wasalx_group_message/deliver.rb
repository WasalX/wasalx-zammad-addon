# SPDX-License-Identifier: AGPL-3.0-only

# Copyright (c) 2026 WasalX
require_relative '../../../../../../../lib/wasalx/rating_window'

class Service::Ticket::Article::Type::WasalxGroupMessage::Deliver < Service::Base
  ARTICLE_TYPE = 'wasalx group message'.freeze
  MAX_ATTACHMENTS = 10
  MAX_FILENAME_LENGTH = 120
  TEMPORARY_FAILURE_CODE = 'WX-DELIVERY-TEMPORARY'.freeze
  TERMINAL_FAILURE_CODE = 'WX-DELIVERY-TERMINAL'.freeze
  TEMPORARY_FAILURE_MESSAGE = 'WasalX delivery is temporarily unavailable. Retry later.'.freeze
  TERMINAL_FAILURE_MESSAGE = 'WasalX delivery could not be queued. Contact an administrator.'.freeze
  UUID_PATTERN = /\A[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i
  DELIVERY_STATES = %w[
    QUEUED SENDING SENT DELIVERED READ FAILED_RETRYABLE FAILED_TERMINAL OUTCOME_UNKNOWN
  ].freeze
  HANDOFF_IDENTITY_KEY = 'wasalx_handoff_identity'.freeze
  HANDOFF_STATE_PRESENT = 'present'.freeze
  HANDOFF_STATE_LEGACY_ABSENT = 'legacy_absent'.freeze
  HANDOFF_FIELDS = %w[channel conversation_id message_id].freeze

  attr_reader :article, :ticket

  def self.execute(**arguments)
    new(**arguments).execute
  end

  def self.handoff_identity_snapshot(ticket)
    generic = HANDOFF_FIELDS.to_h { |key| [key, optional_ticket_attribute(ticket, "wasalx_#{key}")] }.compact
    state = generic.empty? ? HANDOFF_STATE_LEGACY_ABSENT : HANDOFF_STATE_PRESENT
    snapshot = ticket_binding(ticket).merge('state' => state).merge(generic)
    snapshot['native_group_id'] = ticket.group_id if neutral?(snapshot)
    snapshot
  end

  def self.ticket_binding(ticket, connection: ticket.wasalx_connection_id, group: ticket.wasalx_group_id)
    raise ArgumentError, 'Invalid WasalX connection' unless connection.is_a?(String) && UUID_PATTERN.match?(connection)

    { 'ticket_id' => ticket.id, 'connection_id' => connection.dup, 'group_id' => normalized_handoff_text(group) }
  end

  def self.neutral?(handoff)
    ![nil, 'WHATSAPP', 'EMAIL'].include?(handoff['channel'])
  end

  # The platform checks neutral direct-text eligibility against the exact
  # source message and native group on both admission and delivery.
  def self.outbound_destination(handoff, for_delivery: false)
    group = handoff['group_id']
    case handoff['state']
    when HANDOFF_STATE_LEGACY_ABSENT
      raise ArgumentError, 'Invalid legacy WasalX destination' unless group && handoff.slice(*HANDOFF_FIELDS).empty?
    when HANDOFF_STATE_PRESENT
      channel = handoff['channel']
      conversation = handoff['conversation_id']
      raise ArgumentError, 'Invalid WasalX handoff' unless channel && channel.match?(/\A[A-Z][A-Z0-9_]{0,63}\z/) && conversation
      raise ArgumentError, 'WasalX destinations do not match' if group && group != conversation
    else
      raise ArgumentError, 'Invalid WasalX handoff state'
    end

    destination = { connection_id: handoff.fetch('connection_id'), group_id: group, ticket_id: handoff.fetch('ticket_id'),
                    channel: handoff['channel'], conversation_id: handoff['conversation_id'] }.compact
    if neutral?(handoff)
      native_group = handoff['native_group_id']
      raise ArgumentError, 'Missing neutral source' unless handoff['message_id'] && native_group.is_a?(Integer) && native_group.positive?

      destination[:native_group_id] = native_group
    elsif !for_delivery
      return destination
    end

    destination.merge(message_id: handoff['message_id']).compact
  end

  def self.outbound_actor(article, ticket, handoff, attachments: nil)
    user = article.created_by
    raise ArgumentError, 'Agent identity is missing' unless user
    unless neutral?(handoff)
      return { user_id: article.created_by_id, group_ids: user.group_ids_access('read'), group_admin: user.permissions?('admin') }
    end

    raise ArgumentError, 'Agent identity changed' unless user.id == article.created_by_id
    unless article.content_type == 'text/plain' &&
           !article.body.to_s.strip.empty? && article.in_reply_to.to_s.empty? &&
           (attachments || Array(article.attachments)).empty? &&
           (!article.respond_to?(:inline_attachments) || Array(article.inline_attachments).empty?) &&
           !(article.preferences || {})['wasalx_native_reply_intent_id']
      raise ArgumentError, 'Only direct text replies are supported'
    end

    Service::Ticket::WasalxReplyContext.neutral_actor(user: user, ticket: ticket)
  end

  def self.whatsapp_chat?(handoff)
    handoff['group_id'] && [nil, 'WHATSAPP'].include?(handoff['channel'])
  end

  def self.optional_ticket_attribute(ticket, name)
    normalized_handoff_text(ticket.public_send(name)) if ticket.respond_to?(name)
  end

  def self.normalized_handoff_text(value)
    return nil if value.nil? || (value.is_a?(String) && value.match?(/\A[[:space:]]*\z/))
    unless value.is_a?(String) && value == value.strip && value.length <= 512 && !value.match?(/[\p{Cc}\p{Cf}]/)
      raise ArgumentError, 'Invalid WasalX identifier'
    end

    value.dup
  end

  def initialize(article_id:)
    @article = Ticket::Article.find(article_id)
    @ticket = Ticket.find(article.ticket_id)
  end

  def execute
    delivery_error = nil

    Transaction.execute({ reset_user_id: true }) do
      article.with_lock do
        # A duplicate ActiveJob is harmless after the first durable acceptance.
        # A crash before this preference commits repeats the HTTP request with the
        # same idempotency key, so WasalX still creates only one outbox record.
        next if delivered_to_wasalx?

        begin
          validate_article!
          survey = Wasalx::RatingWindow.for_delivery(article, ticket)
          attachments = attachment_descriptors
          # Refresh and verify the route under the same transaction that writes
          # SENDING. The article lock alone does not cover ticket relinking.
          ticket.with_lock { begin_delivery!(survey) }

          response = Wasalx::Client.post(
            '/internal/v1/zammad/outbound',
            outbound_payload(attachments, survey).merge(survey),
            scope: 'zammad:outbound',
            actor: agent_actor(attachments)
          )
          record_acceptance!(response)
        rescue Wasalx::Client::TemporaryRequestFailed => e
          terminal = delivery_attempts >= 4
          record_failure!(e, terminal: terminal)
          delivery_error = e
        rescue Wasalx::Client::PermanentRequestFailed => e
          record_failure!(e, terminal: true)
          delivery_error = e
        rescue KeyError, ArgumentError => e
          permanent = Wasalx::Client::PermanentRequestFailed.new('WasalX delivery input was invalid')
          record_failure!(permanent, terminal: true)
          delivery_error = permanent
        end
      end
    end

    raise delivery_error if delivery_error

    article
  end

  private

  def validate_article!
    fail_permanently!('WasalX ticket changed') unless article.ticket_id == ticket.id
    fail_permanently!('Internal WasalX articles are not communicative') if article.internal != false
    fail_permanently!('Provider-origin WasalX articles are not communicative') if provider_origin?

    sender = Ticket::Article::Sender.lookup(id: article.sender_id)
    fail_permanently!('Only agent-authored WasalX articles are communicative') if sender.nil? || sender.name != 'Agent'

    type = Ticket::Article::Type.lookup(id: article.type_id)
    fail_permanently!("Article type must be '#{ARTICLE_TYPE}'") if type.nil? || type.name != ARTICLE_TYPE
  end

  def fail_permanently!(message)
    raise Wasalx::Client::PermanentRequestFailed, message
  end

  def begin_delivery!(survey)
    ensure_handoff_identity_snapshot!(survey)
    preferences['delivery_retry'] = delivery_attempts + 1
    preferences['delivery_status'] = 'pending'
    preferences['delivery_status_date'] = Time.zone.now
    preferences['delivery_status_message'] = nil
    preferences['wasalx_delivery_error_code'] = nil
    preferences['wasalx_delivery_state'] = 'SENDING'
    article.save!
    update_ticket_status!('SENDING')
  end

  def record_acceptance!(response)
    delivery_id = required_response_text(response, 'id')
    state = required_response_text(response, 'state')
    raise ArgumentError, 'WasalX response state is invalid' if !DELIVERY_STATES.include?(state)

    preferences['delivery_status'] = 'pending'
    preferences['delivery_status_date'] = Time.zone.now
    preferences['delivery_status_message'] = nil
    preferences['wasalx_delivery_id'] = delivery_id
    preferences['wasalx_delivery_state'] = state
    article.save!
    update_ticket_status!(state)
  end

  def record_failure!(_error, terminal:)
    state = terminal ? 'FAILED_TERMINAL' : 'FAILED_RETRYABLE'
    code = terminal ? TERMINAL_FAILURE_CODE : TEMPORARY_FAILURE_CODE
    message = __(terminal ? TERMINAL_FAILURE_MESSAGE : TEMPORARY_FAILURE_MESSAGE)

    preferences['delivery_status'] = 'fail'
    preferences['delivery_status_date'] = Time.zone.now
    preferences['delivery_status_message'] = message
    preferences['wasalx_delivery_error_code'] = code
    preferences['wasalx_delivery_state'] = state
    create_delivery_failed_article!(message, code) if terminal && !preferences['wasalx_delivery_failure_noted']
    article.save!
    update_ticket_status!(state)
  end

  def create_delivery_failed_article!(message, code)
    preferences['wasalx_delivery_failure_noted'] = true
    Ticket::Article.create!(
      ticket_id: ticket.id,
      content_type: 'text/plain',
      body: "#{message} (#{code})",
      internal: true,
      sender: Ticket::Article::Sender.find_by(name: 'System'),
      type: Ticket::Article::Type.find_by(name: 'note'),
      preferences: {
        delivery_article_id_related: article.id,
        delivery_message: true
      },
      updated_by_id: 1,
      created_by_id: 1
    )
  end

  def outbound_payload(attachments, survey)
    handoff = preferences.fetch(HANDOFF_IDENTITY_KEY)
    destination = self.class.outbound_destination(handoff, for_delivery: true)
    {
      native_reply_intent_id: preferences['wasalx_native_reply_intent_id'],
      tenant_id: environment_uuid('WASALX_TENANT_ID'),
      **destination,
      article_id: article.id,
      body: outbound_body,
      content_type: 'text/plain',
      reply_to_article_id: reply_to_article_id,
      idempotency_key: idempotency_key,
      internal: false,
      agent: agent_identity(survey),
      attachments: attachments
    }.compact
  end

  def ensure_handoff_identity_snapshot!(survey)
    # Invalidated surveys settle only against the original reservation.
    binding = if survey[:rating_invalidated]
                self.class.ticket_binding(ticket, connection: survey.fetch(:connection_id), group: survey.fetch(:group_id))
              else
                self.class.ticket_binding(ticket)
              end
    snapshot = persisted_handoff_identity(binding, survey.key?(:rating))
    preferences.delete(HANDOFF_IDENTITY_KEY.to_sym)
    preferences[HANDOFF_IDENTITY_KEY] = snapshot
  end

  def persisted_handoff_identity(binding, verified_survey)
    raw = preferences.fetch(HANDOFF_IDENTITY_KEY) do
      preferences.fetch(HANDOFF_IDENTITY_KEY.to_sym) do
        fail_permanently!('WasalX handoff identity is missing') unless verified_survey
        { 'state' => HANDOFF_STATE_LEGACY_ABSENT }
      end
    end
    fail_permanently!('WasalX handoff identity snapshot is invalid') unless raw.is_a?(Hash)

    handoff = raw.transform_keys(&:to_s)
    # A merge can reassign the article before this job loads it. Only a
    # RatingWindow proof independently binds an older, unbound WhatsApp survey.
    saved = handoff.slice(*binding.keys)
    unless saved == binding || (verified_survey && saved.empty?)
      fail_permanently!('WasalX destination changed')
    end

    generic = handoff.slice(*HANDOFF_FIELDS).transform_values do |value|
      self.class.normalized_handoff_text(value)
    end
    snapshot = binding.merge('state' => handoff['state']).merge(generic)
    fail_permanently!('Invalid survey destination') if verified_survey && !self.class.whatsapp_chat?(snapshot)
    if self.class.neutral?(snapshot)
      fail_permanently!('WasalX native group changed') unless handoff['native_group_id'] == ticket.group_id
      snapshot['native_group_id'] = ticket.group_id
    end
    self.class.outbound_destination(snapshot)
    bind_legacy_survey_author! if verified_survey && saved.empty?
    # A legacy WhatsApp group/chat remains authoritative across later message
    # links. Neutral replies must still belong to the admitted conversation.
    unless self.class.whatsapp_chat?(snapshot)
      %w[channel conversation_id].each do |key|
        current = self.class.optional_ticket_attribute(ticket, "wasalx_#{key}")
        fail_permanently!('WasalX conversation changed') unless generic[key] == current
      end
    end
    snapshot
  end

  def reply_to_article_id
    Service::Ticket::WasalxReplyContext.article_id(
      ticket: ticket, requested: article.respond_to?(:in_reply_to) ? article.in_reply_to : nil,
      excluding_article_id: article.id
    )
  end

  # Older questions used the profile at first send. Never treat a native
  # contact fallback as proof of a previously attempted display name.
  def bind_legacy_survey_author!
    name = current_agent_identity.fetch(:display_name)
    fail_permanently!('Unverified rating author') if delivery_attempts.positive? && article.from != name
    article.from = name
  end

  def current_agent_identity
    Service::Ticket::WasalxReplyContext.agent_identity(user: article.created_by, id: article.created_by_id)
  end

  def agent_identity(survey)
    return current_agent_identity unless survey.key?(:rating)

    # The platform fingerprints this name. Authorization still uses the
    # current user and memberships in agent_actor on every attempt.
    Service::Ticket::WasalxReplyContext.named_agent(id: article.created_by_id, name: article.from)
  end

  def agent_actor(attachments)
    self.class.outbound_actor(article, ticket, preferences.fetch(HANDOFF_IDENTITY_KEY), attachments: attachments)
  rescue NoMethodError, TypeError, ArgumentError
    fail_permanently!('Agent authorization context is invalid')
  end

  def outbound_body
    value = article.respond_to?(:body_as_text) ? article.body_as_text : article.body.to_s
    value.to_s
  end

  def attachment_descriptors
    stores = Array(article.attachments)
    stores.concat(Array(article.inline_attachments)) if article.respond_to?(:inline_attachments)
    stores = stores.uniq { |store| store.id.to_s }
    fail_permanently!("WasalX supports at most #{MAX_ATTACHMENTS} attachments per article") if stores.length > MAX_ATTACHMENTS

    stores.map do |store|
      attachment_id = Integer(store.id)
      fail_permanently!('Attachment ID must be positive') if attachment_id <= 0
      size = Integer(store.size)
      fail_permanently!('Attachment size must be positive') if size <= 0

      {
        id: attachment_id.to_s,
        filename: sanitize_filename(store.filename, attachment_id),
        content_type: attachment_content_type(store),
        size: size
      }
    rescue TypeError, ArgumentError
      fail_permanently!('Attachment descriptor is invalid')
    end
  end

  def attachment_content_type(store)
    values = store.preferences || {}
    value = %w[Content-Type Mime-Type content_type mime_type].map { |key| values[key] }.compact.first
    sanitize_text(value, maximum: 255, fallback: 'application/octet-stream')
  end

  def sanitize_filename(value, attachment_id)
    basename = File.basename(value.to_s.tr('\\', '/'))
    sanitize_text(basename, maximum: MAX_FILENAME_LENGTH, fallback: "attachment-#{attachment_id}")
  end

  def sanitize_text(value, maximum:, fallback:)
    text = value.to_s
    text = text.unicode_normalize(:nfc) if text.respond_to?(:unicode_normalize)
    text = text.gsub(/[[:cntrl:]\u200B-\u200F\u202A-\u202E\u2060-\u206F]/, ' ').gsub(/\s+/, ' ').strip
    text = text[0, maximum]
    text.empty? ? fallback : text
  end

  def required_response_text(response, key)
    value = response[key] if response.is_a?(Hash)
    unless value.is_a?(String) && present_text?(value) && sanitize_text(value, maximum: 255, fallback: '') == value
      raise ArgumentError, "WasalX response #{key} is invalid"
    end

    value
  end

  def update_ticket_status!(state)
    ticket.update!(wasalx_delivery_status: state)
  end

  def idempotency_key
    [
      'zammad',
      environment_uuid('WASALX_TENANT_ID'),
      environment_uuid('WASALX_ZAMMAD_INSTANCE_ID'),
      ticket.id,
      article.id
    ].join(':')
  end

  def delivery_attempts
    preferences['delivery_retry'].to_i
  end

  def environment_uuid(name)
    value = ENV.fetch(name)
    raise ArgumentError, "#{name} must be a UUID" if !value.match?(UUID_PATTERN)

    value
  end

  def delivered_to_wasalx?
    present_text?(preferences['wasalx_delivery_id'])
  end

  def preferences
    article.preferences ||= {}
  end

  def present_text?(value)
    !value.nil? && !value.to_s.strip.empty?
  end

  def provider_origin?
    origin = preferences['wasalx_origin'] || preferences[:wasalx_origin]
    origin == 'provider' || article.subject == 'Sent from WhatsApp device'
  end
end
