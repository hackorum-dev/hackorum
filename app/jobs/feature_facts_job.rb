class FeatureFactsJob < ApplicationJob
  queue_as :default

  def perform
    [ FeatureStats::Cycles.current, FeatureStats::Cycles.named[1], FeatureStats::Cycles.last90 ].compact.each do |cycle|
      FeatureStats::Facts.rebuild!(cycle)
    end
  end
end
