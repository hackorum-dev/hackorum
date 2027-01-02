class OutgoingAttempt < ApplicationRecord
  # Different original IDs can match the same delivery. Take this before
  # any row locks, and release it before talking to Google.
  def self.synchronize
    transaction(requires_new: true) do
      connection.execute("SELECT pg_advisory_xact_lock(hashtextextended('outgoing_attempts', 0))")
      yield
    end
  end

  def self.clear_old_evidence!
    resolved = where.not(returned_at: nil)
    resolved.where.not(content: nil).where.not(message_id: Message.where(sent_at: 30.days.ago..).select(:id))
            .update_all(content: nil)
    resolved.where("send_digest IS NOT NULL OR draft_digest IS NOT NULL")
            .where.not(draft_id: OutgoingDraft.where(status: %w[idle sending]).select(:id))
            .update_all(send_digest: nil, draft_digest: nil)
  end

  def self.for_id(value)
    where(rfc_message_id: MessageIdNormalizer.normalize(value))
  end

  def self.for_draft(draft)
    for_id(draft.rfc_message_id).where(draft_id: draft.id)
  end

  def self.latest(draft)
    for_draft(draft).order(Arel.sql("accepted_at IS NULL"), id: :desc).first
  end

  def self.messages(value)
    id = MessageIdNormalizer.normalize(value)
    Message.where(message_id: [ id, "<#{id}>" ])
  end

  def self.draft_digest(draft)
    files = draft.ordered_files.map do |file|
      [ file.file_name, Drafts::AttachmentAdder.content_type(file.content_type), Digest::SHA256.hexdigest(file.decoded_body) ]
    end
    Digest::SHA256.hexdigest([ draft.sender_alias.email, draft.sender_alias.name,
      draft.reply_to_message_id, draft.reply_to_message.message_id, draft.subject, draft.body, files ].to_json)
  end

  def self.digest(draft, rfc)
    files = draft.ordered_files.map do |file|
      [ file.file_name, Drafts::AttachmentAdder.content_type(file.content_type), Digest::SHA256.hexdigest(file.decoded_body) ]
    end
    Digest::SHA256.hexdigest([ draft.sender_alias.email, draft.sender_alias.name, rfc.recipients&.to, rfc.recipients&.cc,
      draft.reply_to_message_id, draft.reply_to_message.message_id, draft.subject, draft.body, files ].to_json)
  end

  def self.prepare(draft, rfc)
    mail = Mail.new(rfc.encoded)
    new(rfc_message_id: MessageIdNormalizer.normalize(rfc.message_id), draft_id: draft.id,
        send_digest: digest(draft, rfc), draft_digest: draft_digest(draft), parent_id: draft.reply_to_message_id,
        in_reply_to: MessageIdNormalizer.normalize(mail.in_reply_to), sender: mail.from&.sole&.downcase,
        recipients: (Array(mail.to) + Array(mail.cc)).map(&:downcase),
        content: Outgoing::EchoContent.submitted(rfc.encoded, draft.ordered_files.size),
        override: !Rails.env.production? || Hackorum.staging?)
  end

  # Account deletion locks the account before touching drafts and aliases.
  def self.lock_owners(id)
    drafts = OutgoingDraft.where(id: for_id(id).where(returned_at: nil).select(:draft_id))
    User.where(id: drafts.select(:user_id)).order(:id).lock("FOR SHARE").load
  end

  def self.record_return!(id, echo)
    attempts = for_id(id).where(returned_at: nil).lock
    match = attempts.detect { |attempt| echo.matches_attempt?(attempt) }
    return unless match

    draft = OutgoingDraft.lock.find_by(id: match.draft_id)
    if draft&.idle? && MessageIdNormalizer.normalize(draft.rfc_message_id) == id && match.unedited?(draft)
      draft.finish_send!
    end
    settle!(id, keep_digest: draft&.active?)
  end

  # Retries share the reservation. Only the linked submission can be needed for preflight.
  def self.settle!(id, keep_digest: false)
    attempts = for_id(id)
    changes = { returned_at: Time.current, sender: nil, recipients: nil, in_reply_to: nil, parent_id: nil, identity_id: nil }
    unless keep_digest
      changes[:send_digest] = nil
      changes[:draft_digest] = nil
    end
    attempts.where(returned_at: nil).update_all(changes)
    recent = Message.where(id: attempts.select(:message_id), sent_at: 30.days.ago..).select(:id)
    attempts.where(message_id: nil).or(attempts.where.not(message_id: recent)).update_all(content: nil)
  end

  def unchanged?(draft)
    return false unless valid_draft_files?(draft)

    send_digest.present? && send_digest == self.class.digest(draft, Outgoing::MessageBuilder.build(draft))
  rescue Outgoing::RecipientResolver::Error
    false
  end

  def unedited?(draft)
    return false unless valid_draft_files?(draft)
    return draft_digest == self.class.draft_digest(draft) if draft_digest.present?

    unchanged?(draft)
  end

  def proven? = accepted_at.present? || returned_at.present?

  def refuse!(draft, previous_id)
    self.class.synchronize do
      current = OutgoingDraft.lock.find_by(id: draft.id)
      next false if reload.proven?

      delete
      if current && current.send_generation == draft.send_generation &&
          MessageIdNormalizer.normalize(current.rfc_message_id) == rfc_message_id
        current.update_columns(rfc_message_id: previous_id)
      end
      true
    end
  end

  private

  def valid_draft_files?(draft)
    files = draft.draft_attachments.order(:id).limit(PatchPathExtractor::MAX_FILES + 1).to_a
    return false if files.size > PatchPathExtractor::MAX_FILES

    files.none? { |file| file.file_name.blank? || file.body.blank? || !MailParts.valid_base64?(file.body) }
  end
end
