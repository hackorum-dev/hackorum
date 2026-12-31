class SendOutgoingMessageJob < ApplicationJob
  class UnreadableGrant < StandardError; end

  REFUSED = "Sending does not work at the moment. Your authorization was kept, please try again later."
  NOT_ACCEPTED = "Gmail did not accept this mail. Your authorization was kept."
  UNAUTHORIZED = "Gmail refused the authorization twice. It was kept, please try again later. " \
                 "If this happens again, revoke it in the settings and authorize sending again."
  MISSING_SCOPE = "Gmail refused to send this mail. Your authorization was kept. " \
                  "If this happens again, revoke it in the settings and authorize sending again."
  REVOKED = "Google does not accept the authorization any more. Please authorize sending again in the settings."
  UNREADABLE = "The stored authorization can not be read any more. Please authorize sending again in the settings."
  UNCERTAIN = "Could not confirm whether Gmail accepted the mail."
  GAVE_UP = "Google had a problem and all attempts failed."

  NOT_SENT = "The mail was not sent."
  IN_DOUBT = "The mail may have gone out, check the list before sending again."

  queue_as :default

  retry_on Gmail::TransientError, wait: :polynomially_longer, attempts: 5 do |job, error|
    draft = OutgoingDraft.sending.find_by(id: job.arguments.first)
    job.fail_draft(draft, GAVE_UP, error) if draft
  end

  def perform(draft_id)
    draft = OutgoingDraft.find_by(id: draft_id)
    return unless draft && draft.sending?

    ActiveSupport::Notifications.instrument("outgoing.send.attempt", draft_id: draft.id)

    correct_sender = draft.user.sender_alias_for(draft.sender_alias.email)
    if correct_sender && correct_sender.id != draft.sender_alias_id
      draft.update_columns(sender_alias_id: correct_sender.id, updated_at: Time.current)
      draft.sender_alias = correct_sender
    end

    rfc = Outgoing::MessageBuilder.build(draft)
    identity = deliver(draft, rfc)

    msg = nil
    Message.transaction do
      msg = Message.create!(
        # the parent's topic, not draft.topic: that may have been merged away
        topic:                draft.reply_to_message.topic,
        sender:               draft.sender_alias,
        sender_person_id:     draft.sender_alias.person_id,
        reply_to:             draft.reply_to_message,
        reply_to_message_id:  draft.reply_to_message.message_id,
        subject:              rfc.subject,
        body:                 draft.body,
        message_id:           rfc.message_id,
        state:                Message::STATE_PENDING,
        sent_at:              Time.current,
        # nil when the login was disconnected meanwhile
        sent_via_identity_id: Identity.lock("FOR KEY SHARE").where(id: identity.id).pick(:id),
        sent_to_address:      rfc.recipient
      )
      FeedEvents::Recorder.message_received(msg)
      draft.draft_attachments.order(:id).each do |a|
        msg.attachments.create!(file_name: a.file_name, content_type: a.content_type, body: a.body)
      end
      draft.update_columns(
        status:             OutgoingDraft::STATUS_SENT,
        sent_message_id:    msg.id,
        sent_at:            Time.current,
        last_send_error:    nil,
        sending_started_at: nil,
        updated_at:         Time.current
      )
      MessageActivityBuilder.new(msg).process!
    end

    ActiveSupport::Notifications.instrument("outgoing.send.success",
      draft_id: draft_id, message_id: msg.id, recipient: rfc.recipient)
    # Note: a Turbo Stream broadcast lived here but the topic show view has no
    # turbo_stream_from subscription wired up yet, and the message partial relies
    # on request-time locals (number, current_user) that aren't available in the
    # broadcast renderer. Users see the pending message after refreshing the topic.
  rescue OutgoingDraft::NotSendable => e
    fail_draft(draft, e.message, e)
  rescue UnreadableGrant => e
    fail_draft(draft, UNREADABLE, e)
  rescue Gmail::AuthRevokedError => e
    fail_draft(draft, REVOKED, e)
  rescue Gmail::TokenRefusedError => e
    fail_draft(draft, REFUSED, e)
  rescue Gmail::UnauthorizedError => e
    fail_draft(draft, UNAUTHORIZED, e)
  rescue Gmail::UncertainError => e
    fail_draft(draft, UNCERTAIN, e)
  rescue Gmail::PermanentError => e
    fail_draft(draft, e.is_a?(Gmail::ScopeError) ? MISSING_SCOPE : NOT_ACCEPTED, e)
  end

  def fail_draft(draft, message, error)
    ActiveSupport::Notifications.instrument("outgoing.send.failure",
      draft_id: draft.id, reason: error.class.name, message: error.message)
    Rails.logger.error("Sending draft #{draft.id} failed: #{error.class}: #{error.message.to_s.truncate(1000)}")

    outcome = draft.rfc_message_id.present? ? IN_DOUBT : NOT_SENT
    draft.update!(status: OutgoingDraft::STATUS_IDLE, last_send_error: "#{message} #{outcome}", sending_started_at: nil)
  end

  private

  # returns the login that was used
  def deliver(draft, rfc)
    rejected = nil
    begin
      identity = ready_identity(draft, rejected)
      hand_over(draft, rfc, identity)
      identity
    rescue Gmail::UnauthorizedError
      raise if rejected
      rejected = identity.access_token
      retry
    end
  end

  # A stored message id means that gmail may have the mail, a duplicate send then
  # carries the same id. A refusal is only about this attempt, not an earlier one.
  def hand_over(draft, rfc, identity)
    first = draft.rfc_message_id.blank?
    draft.update_columns(rfc_message_id: rfc.message_id) if first
    Gmail::SendClient.send_raw(identity, rfc.encoded)
  rescue Gmail::PermanentError, Gmail::TransientError
    draft.update_columns(rfc_message_id: nil) if first
    raise
  end

  # Reads the conditions before each token request and again after it, so
  # nothing that changed while google answered is missed.
  def ready_identity(draft, rejected)
    3.times do
      identity = draft.send_identity!
      begin
        return identity if OAuth::TokenRefresher.fresh?(identity) && identity.access_token != rejected
        OAuth::TokenRefresher.call(identity)
        rejected = nil
      rescue ActiveRecord::Encryption::Errors::Decryption => e
        raise UnreadableGrant, e.message if identity.drop_unreadable_grant!
      end
    end
    raise Gmail::TransientError, "no usable access token"
  end
end
