class FeatureFactsJob < ApplicationJob
  queue_as :default

  def perform
    queued = MailStatsRefresh.where.not(name: MailStatsRefresh::CACHE).pluck(:name, :id).group_by(&:first)
    cycles = FeatureStats::Cycles.named
    extra = cycles.drop(2).select { |cycle| queued.key?(cycle.key) }
    (cycles.first(2) + [ FeatureStats::Cycles.last90 ] + extra).each do |cycle|
      FeatureStats::Facts.rebuild!(cycle)
      # Leave requests committed during the build for the next run.
      rows = queued[cycle.key]
      MailStatsRefresh.where(id: rows.map(&:last)).delete_all if rows
    end
  end
end
