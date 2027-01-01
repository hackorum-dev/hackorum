class MailEchoReport < ApplicationRecord
  belongs_to :message, -> { select(:id, :topic_id) }
  belongs_to :candidate, -> { select(:id, :topic_id) }, class_name: "Message"

  def self.outstanding
    Message.pending.where.not(id: MailEchoAcknowledgement.select(:message_id))
  end

  def self.alert_ids
    cases = outstanding.where(id: select(:message_id))
    overdue = outstanding.where("COALESCE(sent_at, created_at) < ?", 24.hours.ago)
    submitted = OutgoingAttempt.where.not(message_id: nil)
    overdue = if Rails.env.production? && !Hackorum.staging?
      overdue.where.not(id: submitted.where(override: true).select(:message_id))
    else
      overdue.where(id: submitted.where(override: false).select(:message_id))
    end
    cases.or(overdue).pluck(:id)
  end

  def self.reconcile(pending)
    parent = MessageIdNormalizer.normalize(pending.reply_to_message_id)
    return if parent.blank?

    candidates = Message.sent.where(sent_at: nil, reply_to_message_id: [ parent, "<#{parent}>" ],
                                    created_at: (pending.sent_at - 24.hours)..(pending.sent_at + 24.hours))
    candidates.joins(:sender).where("LOWER(aliases.email) = ?", pending.sender.email.downcase).ids.each do |id|
      create_or_find_by!(message_id: pending.id, candidate_id: id) { |report| report.reason = "early" }
    end
  end

  def self.record(candidate, incoming, reason)
    parent = candidate.reply_to_message_id
    date = incoming.mail.date
    return if parent.blank? || !date.respond_to?(:utc)

    sent = date.utc
    replies = outstanding.where(reply_to_message_id: [ parent, "<#{parent}>" ],
                                sent_at: (sent - 24.hours)..(sent + 24.hours))
    replies.includes(:sender).each do |pending|
      next unless pending.sender.email.casecmp?(candidate.sender.email)

      create_or_find_by!(message_id: pending.id, candidate_id: candidate.id) { |report| report.reason = reason }
    end
  end
end
