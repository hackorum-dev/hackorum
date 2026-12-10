namespace :classify do
  desc "Create the classify bot user and global tags"
  task setup: :environment do
    bot = Classify::Setup.call!
    puts "bot user ##{bot.id} #{bot.username}"
  end

  desc "Delete failed and timed out classification runs so the queue picks the topics again"
  task :requeue_failed, [ :topic_id ] => :environment do |_, args|
    runs = ClassificationRun.where(status: %w[failed timeout])
    runs = runs.where(topic_id: args[:topic_id]) if args[:topic_id].present?
    puts runs.delete_all
  end

  desc "Create classification_states from done runs and locked bot notes"
  task states: :environment do
    skipped = []
    count = Classify::States.backfill!(skipped: skipped)
    puts "#{count} states, #{ClassificationState.human.count} human, #{skipped.size} skipped"
    skipped.each { |s| puts "skipped topic=#{s[:topic_id]} run=#{s[:run_id]}: #{s[:error]}" }
  end

  desc "Rewrite bot notes from classification states (idempotent)"
  task sync_notes: :environment do
    puts Classify::BotNote.sync_all!.map { |outcome, n| "#{outcome}=#{n}" }.join(" ").presence || "no states"
  end
end
