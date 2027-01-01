namespace :mail do
  desc "Check recent sent replies against the receiver INBOX without changing mail"
  task check_echoes: :environment do
    exit 1 unless ListMail::EchoCheck.new.run
  rescue StandardError, SystemStackError
    puts "incomplete"
    exit 1
  end

  desc "List users and teams whose names collide with system or role names"
  task name_conflicts: :environment do
    special = NameReservation::RESERVED_NAMES + NameReservation::ROLE_NAMES
    lines = []
    User.where("lower(username) IN (?)", special).order(:id).each { |u| lines << "User #{u.id} #{u.username}" }
    Team.where("lower(name) IN (?)", special).order(:id).each { |t| lines << "Team #{t.id} #{t.name}" }
    puts(lines.empty? ? "none" : lines)
  end

  desc "Write mailserver account files from mailboxes"
  task render: :environment do
    result = MailConfig::Renderer.call
    puts(result == :skipped ? "skipped" : (result.empty? ? "unchanged" : result.join(" ")))
  rescue MailConfig::Renderer::MissingFragment => e
    abort e.message
  end

  desc "List mail that the IMAP worker refused (run it in the container of the IMAP worker)"
  task refused: :environment do
    entries = ListMail::RefusedFolder.new.entries
    puts "none" if entries.empty?
    entries.each do |e|
      puts [ e.uid, e.received_at&.utc&.iso8601, e.envelope_sender.presence || "-", e.server.presence || "-", e.from, e.subject ].join(" | ")
    end
  rescue ListMail::RefusedFolder::Error => e
    puts e.message
  end

  desc "Import a refused mail into a list: rails mail:accept MAIL_UID=<uid> LIST=<identifier>"
  task accept: :environment do
    uid = ENV["MAIL_UID"].to_s[/\A[1-9]\d*\z/] or abort "MAIL_UID=<uid from mail:refused> is missing"
    list = MailingList.find_by(identifier: ENV["LIST"].to_s) or abort "LIST has to be one of #{MailingList.order(:identifier).pluck(:identifier).join(', ')}"
    message = ListMail::RefusedFolder.new.accept(uid.to_i, list)
    puts "imported #{message.message_id} into #{list.identifier}"
  rescue ListMail::RefusedFolder::Error => e
    abort e.message
  end
end

namespace :mail do
  desc "List unresolved mail without touching IMAP"
  task failed: :environment do
    puts "id | receiver | folder | validity | uid | time | stage | attempts | reason"
    ImapAttempt.unresolved.find_each { |attempt| puts attempt.summary.join(" | ") }
  end

  desc "Retry a failed mail once with the current checks, ID=<id>"
  task retry: :environment do
    id = ENV["ID"].to_s[/\A[1-9]\d*\z/] or abort "Supply ID from mail:failed"
    result = ImapIdleRunner.new.retry_mail(id)
    puts result
    exit 1 if %i[failed changed missed].include?(result)
  rescue StandardError => e
    abort e.class.name
  end

  desc "Acknowledge an inspected mail without importing it, ID=<id>"
  task ack: :environment do
    id = ENV["ID"].to_s[/\A[1-9]\d*\z/] or abort "Supply ID from mail:failed"
    ImapAttempt.unresolved.find_by(id: id)&.acknowledge!
  end
end
