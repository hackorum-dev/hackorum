namespace :features do
  desc "Rebuild feature thread facts (current + last90, or features:facts[all])"
  task :facts, [ :scope ] => :environment do |_t, args|
    cycles = args[:scope] == "all" ? FeatureStats::Cycles.all : [ FeatureStats::Cycles.current, FeatureStats::Cycles.last90 ].compact
    cycles.each { |c| puts "#{c.key}: #{FeatureStats::Facts.rebuild!(c)}" }
  end
end
