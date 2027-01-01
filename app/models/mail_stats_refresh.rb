class MailStatsRefresh < ApplicationRecord
  CACHE = "cache"

  def self.schedule_topics(*ids)
    cycles = FeatureStats::Cycles.named.select { |cycle| Message.where(topic_id: ids, created_at: cycle.range).exists? }
    enqueue(cycles)
  end

  def self.schedule(*times)
    cycles = FeatureStats::Cycles.named.select { |cycle| times.any? { |time| cycle.range.cover?(time) } }
    enqueue(cycles)
  end

  def self.enqueue(cycles)
    # A merge may hold a topic that another writer still needs for orphan adoption.
    insert_all!(cycles.map { |cycle| { name: cycle.key, token: SecureRandom.hex(16) } })
  end
end
