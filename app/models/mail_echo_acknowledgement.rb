class MailEchoAcknowledgement < ApplicationRecord
  def self.acknowledge(id, admin)
    OutgoingAttempt.synchronize do
      message = Message.pending.lock.find_by(id: id)
      next unless message

      find_or_create_by!(message_id: message.id) { |row| row.admin_id = admin.id }
    end
  end
end
