class MailRebuild < ApplicationRecord
  # db:prepare can load schema.rb on a new database without running the migration.
  def self.initialize_empty!
    return if exists? || MailRepair.exists? || MailRepair.unfinished.exists?

    create!(id: 1, completed_at: Time.current)
  end

  def self.complete?
    where(id: 1).where.not(completed_at: nil).exists? && !MailRepair.unfinished.exists?
  end

  def self.run!
    raise ArgumentError if MailRepair.capture!.any?

    transaction do
      rebuild = lock.find(1)
      raise ArgumentError if MailRepair.unfinished.exists?
      general!
      Stats::Lists::Builder.new.run!
      FeatureStats::Cycles.all.each { |cycle| FeatureStats::Facts.rebuild!(cycle) }
      Stats::Cache.invalidate!
      raise ArgumentError if MailRepair.unfinished.exists?
      rebuild.update!(completed_at: Time.current)
    end
  end

  def self.general!
    system({ "FROM" => nil, "TO" => nil }, RbConfig.ruby, Rails.root.join("script/build_stats.rb").to_s, "all",
           out: File::NULL, err: File::NULL, exception: true)
  end
end
