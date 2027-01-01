class OutgoingAttempt < ApplicationRecord
  # Different original IDs can match the same delivery. Take this before
  # any row locks, and release it before talking to Google.
  def self.synchronize
    transaction(requires_new: true) do
      connection.execute("SELECT pg_advisory_xact_lock(hashtextextended('outgoing_attempts', 0))")
      yield
    end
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
        send_digest: digest(draft, rfc), parent_id: draft.reply_to_message_id,
        in_reply_to: MessageIdNormalizer.normalize(mail.in_reply_to), sender: mail.from&.sole&.downcase,
        recipients: (Array(mail.to) + Array(mail.cc)).map(&:downcase),
        content: Outgoing::EchoContent.submitted(rfc.encoded, draft.ordered_files.size),
        override: !Rails.env.production? || Hackorum.staging?)
  end

  def self.record_return!(id, incoming, parts, list)
    return if list.post_address.blank?

    attempts = for_id(id).where(returned_at: nil, message_id: nil).lock.to_a
    return if attempts.empty?

    actual = Outgoing::EchoContent.from_mail(incoming.mail, parts)
    parent = MessageIdNormalizer.normalize(incoming.mail.in_reply_to)
    match = attempts.find do |attempt|
      attempt.submitted_at && attempt.sender == incoming.from_addresses.sole.downcase &&
        attempt.recipients.include?(list.post_address.downcase) && parent.present? &&
        parent == attempt.in_reply_to && Message.exists?(attempt.parent_id) &&
        incoming.within_send_window?(attempt.submitted_at) &&
        Outgoing::EchoContent.differences(attempt.content, actual).empty?
    end
    return unless match

    draft = OutgoingDraft.lock.find_by(id: match.draft_id)
    if draft&.idle? && MessageIdNormalizer.normalize(draft.rfc_message_id) == id && match.unchanged?(draft)
      draft.finish_send!
    end
    changes = { returned_at: Time.current, content: nil, sender: nil, recipients: nil,
                in_reply_to: nil, parent_id: nil, identity_id: nil }
    changes[:send_digest] = nil unless draft&.active?
    for_id(id).update_all(changes)
  end

  def unchanged?(draft)
    send_digest.present? && send_digest == self.class.digest(draft, Outgoing::MessageBuilder.build(draft))
  rescue Outgoing::RecipientResolver::MissingPostAddressError, Outgoing::RecipientResolver::MissingDevOverrideError,
         Outgoing::RecipientResolver::RealListAddressInDevError
    false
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
end
