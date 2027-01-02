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
  RECIPIENTS_CHANGED = "Recipients changed after confirmation. Reload the composer and confirm again."
  RECIPIENTS_UNCONFIRMED = "Recipients could not be verified against confirmation. Reload the composer and confirm again."

  NOT_SENT = "The mail was not sent."
  IN_DOUBT = "The mail may have gone out, check the list before sending again."

  queue_as :default

  retry_on Gmail::TransientError, wait: :polynomially_longer, attempts: 5 do |job, error|
    draft_id, generation = job.arguments
    OutgoingDraft.with_send_lock(draft_id, generation || 0) do |draft|
      job.fail_draft(draft, GAVE_UP, error)
    end
  end

  # Jobs queued before the migration have generation zero.
  def perform(draft_id, generation = 0, recipients_digest = nil)
    OutgoingDraft.with_send_lock(draft_id, generation) do |draft|
      if generation.zero? && draft.rfc_message_id.present?
        next self.class.reopen(draft, UNCERTAIN)
      end

      # Consume this job before handover. Only a safe retry gets the next number.
      claimed = draft.with_current_send do |current|
        current.update_columns(send_generation: generation + 1)
        current
      end
      send_draft(claimed, recipients_digest) if claimed
    rescue Gmail::TransientError
      self.arguments = [ draft_id, generation + 1, recipients_digest ]
      raise
    end
  end

  def fail_draft(draft, message, error)
    ActiveSupport::Notifications.instrument("outgoing.send.failure",
      draft_id: draft.id, reason: error.class.name, message: error.message)
    Rails.logger.error("Sending draft #{draft.id} failed: #{error.class}: #{error.message.to_s.truncate(1000)}")

    self.class.reopen(draft, message)
  end

  def self.reopen(draft, message)
    OutgoingAttempt.synchronize do
      attempt = OutgoingAttempt.latest(draft) if draft.rfc_message_id.present?
      if attempt&.proven? && attempt.unedited?(draft)
        next Outgoing::Completion.call(draft, nil, attempt)
      end

      draft.with_current_send do |current|
        if attempt && attempt.unchanged?(current) && OutgoingAttempt.messages(current.rfc_message_id).exists?
          current.hold_for_inspection!
          next
        end
        outcome = current.rfc_message_id.present? ? IN_DOUBT : NOT_SENT
        current.update!(status: OutgoingDraft::STATUS_IDLE, last_send_error: "#{message} #{outcome}", sending_started_at: nil)
      end
    end
  end

  private

  def send_draft(draft, recipients_digest)
    ActiveSupport::Notifications.instrument("outgoing.send.attempt", draft_id: draft.id)

    if draft.rfc_message_id.present?
      previous = OutgoingAttempt.latest(draft)
      if previous&.proven? && previous.unedited?(draft)
        return Outgoing::Completion.call(draft, nil, previous)
      end
    end

    verified_recipients!(draft, recipients_digest)

    correct_sender = draft.user.sender_alias_for(draft.sender_alias.email)
    if correct_sender && correct_sender.id != draft.sender_alias_id
      changed = draft.with_current_send do |current|
        current.update_columns(sender_alias_id: correct_sender.id, updated_at: Time.current)
      end
      return unless changed
      draft.sender_alias = correct_sender
    end

    if draft.draft_attachments.count > PatchPathExtractor::MAX_FILES
      raise OutgoingDraft::NotSendable, "Remove files to send at most #{PatchPathExtractor::MAX_FILES} attachments."
    end

    rfc = Outgoing::MessageBuilder.build(draft)
    verify_built_recipients!(rfc, recipients_digest)
    if draft.rfc_message_id.present?
      previous = OutgoingAttempt.latest(draft)
      if previous&.send_digest == OutgoingAttempt.digest(draft, rfc)
        return Outgoing::Completion.call(draft, nil, previous) if previous.proven?
      else
        rfc = Outgoing::MessageBuilder.build(draft, message_id: Outgoing::MessageBuilder.new_message_id)
        verify_built_recipients!(rfc, recipients_digest)
      end
    end

    4.times do
      attempt = OutgoingAttempt.prepare(draft, rfc)
      result = deliver(draft, rfc, attempt, recipients_digest)
      case result
      in :collision
        rfc = Outgoing::MessageBuilder.build(draft, message_id: Outgoing::MessageBuilder.new_message_id)
        verify_built_recipients!(rfc, recipients_digest)
      in [ :sent, accepted ]
        return Outgoing::Completion.call(draft, rfc, accepted)
      in [ :recovered, previous ]
        return Outgoing::Completion.call(draft, nil, previous)
      else
        return
      end
    end
    raise Gmail::TransientError, "could not allocate a Message-ID"
  rescue OutgoingDraft::NotSendable => e
    fail_draft(draft, e.message, e)
  rescue Outgoing::RecipientResolver::Error => e
    fail_draft(draft, Outgoing::RecipientResolver.user_message(e), e)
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

  def verified_recipients!(draft, recipients_digest)
    raise OutgoingDraft::NotSendable, RECIPIENTS_UNCONFIRMED if recipients_digest.blank?

    recipients = OutgoingDraft.uncached do
      draft.reply_to_message.reload
      Outgoing::RecipientResolver.for(draft)
    end
    unless ActiveSupport::SecurityUtils.secure_compare(recipients.digest, recipients_digest.to_s)
      raise OutgoingDraft::NotSendable, RECIPIENTS_CHANGED
    end
    recipients
  rescue Outgoing::RecipientResolver::Error => e
    raise OutgoingDraft::NotSendable, Outgoing::RecipientResolver.user_message(e)
  end

  def verify_built_recipients!(rfc, recipients_digest)
    return unless rfc.recipients

    unless ActiveSupport::SecurityUtils.secure_compare(rfc.recipients.digest, recipients_digest.to_s)
      raise OutgoingDraft::NotSendable, RECIPIENTS_CHANGED
    end
  end

  def deliver(draft, rfc, attempt, recipients_digest)
    rejected = nil
    identity = nil
    begin
      3.times do
        verified_recipients!(draft, recipients_digest)
        identity = ready_identity(draft, rejected)
        result = hand_over(draft, rfc, identity, attempt, recipients_digest)
        case result
        when :changed then next
        when :collision then return :collision
        when Array then return result
        else return
        end
      end
      raise Gmail::TransientError, "send authorization kept changing"
    rescue Gmail::UnauthorizedError
      raise if rejected
      rejected = identity.access_token
      attempt = attempt.dup
      retry
    end
  end

  # A stored message id means that gmail may have the mail, a duplicate send then
  # carries the same id. A refusal is only about this attempt, not an earlier one.
  def hand_over(draft, rfc, identity, attempt, recipients_digest)
    previous_id = draft.rfc_message_id
    ready = OutgoingAttempt.synchronize do
      draft.with_current_send do |current|
        next unless current.rfc_message_id == previous_id
        previous = OutgoingAttempt.latest(current) if previous_id.present?
        if previous_id.present? && !previous
          OutgoingAttempt.create!(draft_id: current.id, rfc_message_id: MessageIdNormalizer.normalize(previous_id))
        end
        if previous&.proven? && previous.unedited?(current)
          next [ :recovered, previous ]
        end
        if previous && previous.send_digest == attempt.send_digest && previous.rfc_message_id == attempt.rfc_message_id
          if OutgoingAttempt.messages(rfc.message_id).exists?
            current.hold_for_inspection!
            next
          end
        elsif OutgoingAttempt.for_id(rfc.message_id).exists? || OutgoingAttempt.messages(rfc.message_id).exists?
          next :collision
        end

        verified_recipients!(current, recipients_digest)
        next :changed unless still_authorized?(current, identity)
        current.update_columns(rfc_message_id: rfc.message_id)
        attempt.update!(submitted_at: Time.current)
      end
    end
    return ready unless ready == true

    draft.rfc_message_id = rfc.message_id
    begin
      Gmail::SendClient.send_raw(identity, rfc.encoded)
    rescue Gmail::PermanentError, Gmail::TransientError
      return [ :sent, attempt ] unless attempt.refuse!(draft, previous_id)
      draft.rfc_message_id = previous_id
      raise
    end
    OutgoingAttempt.synchronize { attempt.update_columns(accepted_at: Time.current, identity_id: identity.id) }
    [ :sent, attempt ]
  end

  # A disconnect or merge may hold the draft lock. Recheck after waiting
  # and leave any token refresh to ready_identity outside the transaction.
  def still_authorized?(draft, identity)
    login = draft.send_identity!
    login == identity && OAuth::TokenRefresher.fresh?(login) && login.access_token == identity.access_token
  rescue ActiveRecord::Encryption::Errors::Decryption
    false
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
