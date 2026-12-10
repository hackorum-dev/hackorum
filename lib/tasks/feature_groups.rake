namespace :feature_groups do
  desc "Apply feature group tree decision files (all of db/data/feature_groups, or one file); idempotent"
  task :apply, [ :file ] => :environment do |_, args|
    files = args[:file].present? ? [ args[:file] ] : Dir[Rails.root.join("db/data/feature_groups/*.json")].sort
    files.each do |file|
      notes = []
      counts = FeatureGroups::TreeApply.apply!(JSON.parse(File.read(file))) { |outcome, label| notes << "  #{outcome}: #{label}" }
      puts "#{File.basename(file)}: #{counts.sort.map { |outcome, n| "#{outcome} #{n}" }.join(', ')}"
      notes.each { |line| puts line }
    end
  end
end
