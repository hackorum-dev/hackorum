class MailRepair < ApplicationRecord
  OUTCOMES = %w[confirmed repaired unchanged].freeze

  def self.unfinished
    sends = Message.sent.where("sent_at IS NOT NULL OR sent_via_identity_id IS NOT NULL")
    return sends unless connection.data_source_exists?(:mail_repairs)

    # A legacy send can lose its only marker when the login is deleted.
    sends.or(Message.sent.where(id: select(:message_id))).where.not(id: where(outcome: OUTCOMES).select(:message_id))
  end

  def self.capture!
    transaction do
      rebuild = MailRebuild.lock.find_or_create_by!(id: 1)
      ids = unfinished.ids
      if ids.any?
        rebuild.update!(completed_at: nil)
        insert_all(ids.map { |id| { message_id: id } })
      end
      ids.sort
    end
  end

  def self.reopen!(id)
    transaction do
      rebuild = MailRebuild.lock.find(1)
      repair = lock.find(id)
      raise ArgumentError unless repair.outcome == "unchanged"

      rebuild.update!(completed_at: nil)
      repair.update!(outcome: nil)
      MailRepairEvent.create!(message_id: id, action: "reopened")
    end
  end
end
