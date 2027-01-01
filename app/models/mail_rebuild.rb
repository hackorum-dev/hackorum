class MailRebuild < ApplicationRecord
  # db:prepare can load schema.rb on a new database without running the migration.
  def self.initialize_empty!
    return if exists? || MailRepair.exists? || MailRepair.unfinished.exists?

    create!(id: 1, completed_at: Time.current)
  end

  def self.complete?
    where(id: 1).where.not(completed_at: nil).exists? && !MailRepair.unfinished.exists?
  end
end
