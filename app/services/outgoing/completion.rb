module Outgoing
  class Completion
    def self.call(draft, rfc, attempt)
      files = draft.ordered_files
      message_id = rfc ? rfc.message_id : draft.rfc_message_id
      subject = rfc ? rfc.subject : draft.subject
      recipient = nil

      msg = completion_transaction do
        attempt.reload
        # Disconnect and account deletion both lock the account first.
        unless User.active.lock("FOR SHARE").find_by(id: draft.user_id)
          attempt.update_columns(identity_id: nil, send_digest: nil, draft_digest: nil)
          next
        end
        topic = lock_parent_topic(draft.reply_to_message_id)
        current = OutgoingDraft.lock.find_by(id: draft.id)
        if current
          next unless current.send_generation == draft.send_generation && current.rfc_message_id == message_id
          next unless current.sending? || (current.idle? && attempt.unedited?(current))
        end

        if attempt.returned_at.present? || OutgoingAttempt.messages(message_id).exists?
          attempt.update_columns(identity_id: nil, send_digest: nil, draft_digest: nil)
          current&.finish_send!
          next
        end

        next unless attempt.accepted_at.present?

        recipient = rfc ? rfc.recipient : Array(attempt.recipients).join(", ")

        # A failed counter update can leave the sender incremented in memory.
        sender = Alias.find(draft.sender_alias_id)
        pending = Message.create!(
          topic:                topic,
          sender:               sender,
          sender_person_id:     sender.person_id,
          reply_to:             draft.reply_to_message,
          reply_to_message_id:  attempt.in_reply_to,
          subject:              subject,
          body:                 draft.body,
          message_id:           message_id,
          state:                Message::STATE_PENDING,
          sent_at:              attempt.accepted_at || Time.current,
          # nil when the login was disconnected meanwhile
          sent_via_identity_id: Identity.lock("FOR KEY SHARE").where(id: attempt.identity_id).pick(:id),
          sent_to_address:      recipient
        )
        MailEchoReport.reconcile(pending)
        FeedEvents::Recorder.message_received(pending)
        files.each do |a|
          pending.attachments.create!(file_name: a.file_name, content_type: a.content_type, body: a.body)
        end
        attempt.update_columns(message_id: pending.id, identity_id: nil, send_digest: nil, draft_digest: nil)
        current&.finish_send!(pending)
        MessageActivityBuilder.new(pending).process!
        pending
      end

      return unless msg

      ActiveSupport::Notifications.instrument("outgoing.send.success",
        draft_id: draft.id, message_id: msg.id, recipient: recipient)
    end

    # A late parent import can lock the sender before the topic. Gmail has
    # already accepted the mail, so retry only the rolled back database work.
    def self.completion_transaction(&block)
      retries = 0
      begin
        OutgoingAttempt.synchronize(&block)
      rescue ActiveRecord::Deadlocked, ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid => e
        raise if e.is_a?(ActiveRecord::RecordInvalid) && !e.record.errors.of_kind?(:message_id, :taken)
        raise if retries == 3
        retries += 1
        retry
      end
    end

    # Merges lock topics before drafts. If a merge won, release the old
    # topic lock before following the parent to avoid reversing topic order.
    def self.lock_parent_topic(parent_id)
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
  end
end
