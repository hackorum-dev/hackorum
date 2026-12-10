namespace :triage do
  desc "Create the triage bot user and global tags"
  task setup: :environment do
    bot = Triage::Setup.call!
    puts "bot user ##{bot.id} #{bot.username}"
  end

  def admin_from_env(required: true)
    name = ENV["ADMIN"]
    return nil if name.blank? && !required

    admin = User.find_by(username: name) if name.present?
    abort "set ADMIN to the username of an admin user" unless admin&.admin?
    admin
  end

  desc "Queue another triage run for a topic"
  task :requeue, [ :topic_id ] => :environment do |_, args|
    request = Triage::Queue.requeue!(Topic.find(args[:topic_id]), by: admin_from_env(required: false))
    puts "request ##{request.id} for topic ##{request.topic_id}"
  end

  desc "Release the held triage of a topic (ADMIN=username)"
  task :release, [ :topic_id ] => :environment do |_, args|
    Triage::Holds.release!(Topic.find(args[:topic_id]), by: admin_from_env)
    puts "released topic ##{args[:topic_id]}"
  end

  desc "Clear the security hold of a topic (ADMIN=username)"
  task :clear, [ :topic_id ] => :environment do |_, args|
    Triage::Holds.clear!(Topic.find(args[:topic_id]), by: admin_from_env)
    puts "cleared topic ##{args[:topic_id]}"
  end

  desc "Write bot notes and commit links for every current published triage run"
  task publish: :environment do
    abort "Triage bot user missing, run bin/rails triage:setup first" unless Triage.bot_user_id

    runs = TriageRun.done.latest_for(TriageRun.done.select(:topic_id)).to_a
    count = runs.count do |run|
      next false unless run.published?

      Bugs::BotTags.publish!(run)
      true
    rescue => e
      Rails.logger.warn("triage: publish of run #{run.id} failed: #{e.class}: #{e.message}")
      false
    end
    puts count
  end

  desc "Apply impact ratings scored outside triage runs (all of db/data/triage_rescore, or one file); idempotent"
  task :rescore, [ :file ] => :environment do |_, args|
    files = args[:file].present? ? [ args[:file] ] : Dir[Rails.root.join("db/data/triage_rescore/*.json")].sort
    files.each do |file|
      label = File.basename(file, ".json")
      counts = Triage::Rescore.apply!(JSON.parse(File.read(file)), label:)
      puts "#{label}: #{counts.sort.map { |outcome, n| "#{outcome} #{n}" }.join(', ')}"
    end
  end

  desc "Delete the same-bug link of two topics and keep it deleted (ADMIN=username)"
  task :unlink, [ :topic_id, :other_topic_id ] => :environment do |_, args|
    admin = admin_from_env(required: false)
    topic = Topic.find(args[:topic_id]).final_topic
    other = Topic.find(args[:other_topic_id]).final_topic
    abort "a thread cannot be unlinked from itself" if topic == other

    low, high = TriageLink.pair(topic.id, other.id)
    linked = TriageLink.exists?(topic_id: low, other_topic_id: high)
    recorded = Triage::Dismissals.dismiss_link!(topic.id, other.id, by: admin)
    puts linked ? "unlinked" : "no link, #{recorded ? 'dismissal recorded' : 'already dismissed'}"
  end

  desc "Delete failed and timed out triage runs (of one topic, of one failure kind) and queue their topics again"
  task :requeue_failed, [ :topic_id, :kind ] => :environment do |_, args|
    puts Triage::Queue.requeue_failed!(args[:topic_id].presence, kind: args[:kind].presence)
  end
end
