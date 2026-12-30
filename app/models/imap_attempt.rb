class ImapAttempt < ApplicationRecord
  belongs_to :imap_sync_state

  scope :unfinished, -> { where(failed_at: nil) }
  scope :unresolved, -> { where.not(failed_at: nil).where(acknowledged_at: nil) }
  scope :failures, -> { unresolved.where.not(reason: "missed") }

  def fail!(code)
    update!(reason: code, failed_at: Time.current)
  end

  def synchronize(&block)
    key = [ receiver, folder, uidvalidity, uid ].to_json
    AdvisoryLock.with_lock("imap_attempt:#{key}", wait: true, &block)
  end

  def acknowledge!
    synchronize { self.class.unresolved.where(id: id).update_all(acknowledged_at: Time.current) }
  end

  def summary
    [ id, receiver, folder, uidvalidity, uid, failed_at.utc.iso8601, stage, attempts, reason ]
  end
end
