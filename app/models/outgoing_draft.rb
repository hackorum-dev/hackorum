class OutgoingDraft < ApplicationRecord
  # the message is for the user
  class NotSendable < StandardError; end

  STATUS_IDLE    = "idle"
  STATUS_SENDING = "sending"
  STATUS_SENT    = "sent"

  STATUSES = [ STATUS_IDLE, STATUS_SENDING, STATUS_SENT ].freeze
  MAX_ATTACHMENT_BYTES = 2.megabytes

  belongs_to :user
  belongs_to :topic
  belongs_to :reply_to_message, class_name: "Message"
  belongs_to :sender_alias, class_name: "Alias"
  # nil when the login was disconnected
  belongs_to :identity, optional: true
  belongs_to :sent_message, class_name: "Message", optional: true
  belongs_to :created_via_token, class_name: "ApiToken", optional: true
  belongs_to :last_edited_via_token, class_name: "ApiToken", optional: true
  has_many :draft_attachments, dependent: :delete_all

  validates :subject, presence: true
  validates :status, inclusion: { in: STATUSES }
  # `if:` gates whether the validation runs on this record; `conditions:` scopes the existence query against other rows. Both are needed to mirror the DB partial unique index.
  validates :user_id,
            uniqueness: {
              scope: :reply_to_message_id,
              conditions: -> { where(status: [ STATUS_IDLE, STATUS_SENDING ]) }
            },
            if: :active?

  scope :idle,    -> { where(status: STATUS_IDLE) }
  scope :sending, -> { where(status: STATUS_SENDING) }
  scope :sent,    -> { where(status: STATUS_SENT) }
  scope :stale_sending, ->(threshold = 20.minutes.ago) {
    sending.where("sending_started_at < ?", threshold)
  }

  def idle?    = status == STATUS_IDLE
  def sending? = status == STATUS_SENDING
  def sent?    = status == STATUS_SENT
  def active?  = idle? || sending?

  # Use the same loaded files for encoding and for completion after Gmail.
  def ordered_files = draft_attachments.to_a.sort_by(&:id)

  def attachment_bytes = draft_attachments.sum(:byte_size)

  # changes with every edit of the text or the files
  def version = updated_at.utc.iso8601(6)

  # A session lock lets the reset job skip a slow send without keeping a
  # transaction open while Gmail answers.
  def self.with_send_lock(id, generation, wait: true)
    uncached do
      AdvisoryLock.with_lock("outgoing_draft:#{id}", wait: wait) do
        draft = sending.find_by(id: id, send_generation: generation)
        yield draft if draft
      end
    end
  end

  # A reconnect loses the session lock. Check ownership again with each write.
  def with_current_send
    self.class.transaction do
      current = self.class.sending.lock.find_by(id: id, send_generation: send_generation,
                                               sending_started_at: sending_started_at)
      yield current if current
    end
  end

  # The login to send with. It goes by the address, not by the login the draft was made with.
  # Uncached: the conditions can change in another process while a job or request runs.
  def send_identity!
    self.class.uncached do
      owner = User.active.find_by(id: user_id)
      raise NotSendable, "Your account may not send mail at the moment. The draft is kept." unless owner&.has_feature?(:email_sending)

      address = sender_alias.email
      owner.identities.send_authorized.for_address(address).newest_grant_first.first ||
        raise(NotSendable, "Sending from #{address} is not authorized. Authorize this address again in the settings, " \
                           "or delete this draft and make a new one with another address.")
    end
  end

  CONFLICT = "Message-ID conflict. The mail may have gone out. Check the list before editing this draft. Reload after editing."

  def send_conflict?
    return false if sent? || rfc_message_id.blank?
    return false unless OutgoingAttempt.messages(rfc_message_id).exists?

    attempt = OutgoingAttempt.latest(self)
    attempt && !attempt.proven? && attempt.unchanged?(self)
  end

  def finish_send!(message = nil)
    Rails.logger.warn("Outgoing draft #{id} completed with an occupied Message-ID") unless message
    OutgoingAttempt.where(draft_id: id).update_all(send_digest: nil, draft_digest: nil, identity_id: nil)
    update_columns(status: STATUS_SENT, sent_message_id: message&.id, sent_at: Time.current,
                   last_send_error: nil, sending_started_at: nil, updated_at: Time.current)
  end

  def hold_for_inspection!
    update!(status: STATUS_IDLE, last_send_error: CONFLICT, sending_started_at: nil)
  end

  def failed? = idle? && last_send_error.present?

  # Use status_was, not sent?: the sending->sent transition save needs readonly? to
  # return false at the moment of write, and factory inserts of status: 'sent' must succeed.
  def readonly? = persisted? && status_was == STATUS_SENT
end
