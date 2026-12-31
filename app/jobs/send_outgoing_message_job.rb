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
    OutgoingDraft.with_send_lock(*job.arguments) do |draft|
      job.fail_draft(draft, GAVE_UP, error)
    end
  end

  # Jobs queued before the migration have generation zero.
  def perform(draft_id, generation = 0)
    OutgoingDraft.with_send_lock(draft_id, generation) do |draft|
      if generation.zero? && draft.rfc_message_id.present?
        next self.class.reopen(draft, UNCERTAIN)
      end

      # Consume this job before handover. Only a safe retry gets the next number.
      claimed = draft.with_current_send do |current|
        current.update_columns(send_generation: generation + 1)
        current
      end
      send_draft(claimed) if claimed
    rescue Gmail::TransientError
      self.arguments = [ draft_id, generation + 1 ]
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
    draft.with_current_send do |current|
      outcome = current.rfc_message_id.present? ? IN_DOUBT : NOT_SENT
      current.update!(status: OutgoingDraft::STATUS_IDLE, last_send_error: "#{message} #{outcome}", sending_started_at: nil)
    end
  end

  private

  def send_draft(draft)
    ActiveSupport::Notifications.instrument("outgoing.send.attempt", draft_id: draft.id)

    correct_sender = draft.user.sender_alias_for(draft.sender_alias.email)
    if correct_sender && correct_sender.id != draft.sender_alias_id
      changed = draft.with_current_send do |current|
        current.update_columns(sender_alias_id: correct_sender.id, updated_at: Time.current)
      end
      return unless changed
      draft.sender_alias = correct_sender
    end

    rfc = Outgoing::MessageBuilder.build(draft)
    files = draft.ordered_files
    identity = deliver(draft, rfc)
    return unless identity

    msg = completion_transaction do
      # Disconnect and account deletion both lock the account first.
      User.lock("FOR SHARE").find(draft.user_id)
      topic = lock_parent_topic(draft.reply_to_message_id)
      current = OutgoingDraft.lock.find_by(id: draft.id)
      if current
        next unless current.send_generation == draft.send_generation && current.rfc_message_id == rfc.message_id
        next unless current.sending? || (current.idle? && unchanged?(current, draft, rfc, files))
      end

      # A failed counter update can leave the sender incremented in memory.
      sender = Alias.find(draft.sender_alias_id)
      pending = Message.create!(
        topic:                topic,
        sender:               sender,
        sender_person_id:     sender.person_id,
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
      FeedEvents::Recorder.message_received(pending)
      files.each do |a|
        pending.attachments.create!(file_name: a.file_name, content_type: a.content_type, body: a.body)
      end
      current&.update_columns(
        status:             OutgoingDraft::STATUS_SENT,
        sent_message_id:    pending.id,
        sent_at:            Time.current,
        last_send_error:    nil,
        sending_started_at: nil,
        updated_at:         Time.current
      )
      MessageActivityBuilder.new(pending).process!
      pending
    end

    return unless msg

    ActiveSupport::Notifications.instrument("outgoing.send.success",
      draft_id: draft.id, message_id: msg.id, recipient: rfc.recipient)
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

  # A late parent import can lock the sender before the topic. Gmail has
  # already accepted the mail, so retry only the rolled back database work.
  def completion_transaction(&block)
    retries = 0
    begin
      Message.transaction(requires_new: true, &block)
    rescue ActiveRecord::Deadlocked
      raise if retries == 3
      retries += 1
      retry
    end
  end

  # Merges lock topics before drafts. If a merge won, release the old
  # topic lock before following the parent to avoid reversing topic order.
  def lock_parent_topic(parent_id)
    parent = Message.where(id: parent_id)
    loop do
      topic = Topic.transaction(requires_new: true) do
        id = parent.pick(:topic_id)
        Topic.hold_off_merge!(id)
        raise ActiveRecord::Rollback unless parent.pick(:topic_id) == id
        Topic.find(id)
      end
      return topic if topic
    end
  end

  def unchanged?(current, draft, rfc, files)
    return false unless current.body == draft.body && current.subject == draft.subject &&
                        current.sender_alias_id == draft.sender_alias_id && current.reply_to_message_id == draft.reply_to_message_id
    return false unless current.sender_alias.email == draft.sender_alias.email && current.sender_alias.name == draft.sender_alias.name
    return false unless current.reply_to_message.message_id == draft.reply_to_message.message_id

    values = ->(file) { [ file.file_name, file.content_type, file.body ] }
    return false unless current.ordered_files.map(&values) == files.map(&values)

    Outgoing::MessageBuilder.build(current).recipients == rfc.recipients
  rescue Outgoing::RecipientResolver::MissingPostAddressError, Outgoing::RecipientResolver::MissingDevOverrideError,
         Outgoing::RecipientResolver::RealListAddressInDevError
    false
  end

  # returns the login that was used
  def deliver(draft, rfc)
    rejected = nil
    identity = nil
    begin
      3.times do
        identity = ready_identity(draft, rejected)
        case hand_over(draft, rfc, identity)
        when :changed then next
        when true then return identity
        else return
        end
      end
      raise Gmail::TransientError, "send authorization kept changing"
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
    ready = draft.with_current_send do |current|
      next unless current.rfc_message_id == draft.rfc_message_id
      next :changed unless still_authorized?(current, identity)
      !first || current.update_columns(rfc_message_id: rfc.message_id)
    end
    return ready unless ready == true

    Gmail::SendClient.send_raw(identity, rfc.encoded)
    true
  rescue Gmail::PermanentError, Gmail::TransientError
    if first
      draft.with_current_send do |current|
        current.update_columns(rfc_message_id: nil) if current.rfc_message_id == rfc.message_id
      end
    end
    raise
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
