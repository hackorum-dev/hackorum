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

  desc "Release all dry-run triage results (ADMIN=username)"
  task release_dry: :environment do
    puts Triage::Holds.release_all_dry!(by: admin_from_env)
  end

  desc "Release one dry-run triage result (ADMIN=username)"
  task :release_run, [ :run_id ] => :environment do |_, args|
    Triage::Holds.release_dry!(TriageRun.find(args[:run_id]), by: admin_from_env)
    puts "released run ##{args[:run_id]}"
  end

  desc "Delete the same-bug link of two topics"
  task :unlink, [ :topic_id, :other_topic_id ] => :environment do |_, args|
    puts TriageLink.unlink!(args[:topic_id].to_i, args[:other_topic_id].to_i) ? "unlinked" : "no link"
  end

  desc "Delete failed and timed out triage runs so the queue picks the topics again"
  task :requeue_failed, [ :topic_id ] => :environment do |_, args|
    puts Triage::Queue.requeue_failed!(args[:topic_id].presence)
  end
end
