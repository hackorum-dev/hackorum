require_relative "../config/environment"

begin
  case ARGV
  in [ "preview", manifest, plan ]
    repair = Outgoing::ArchiveRepair.new(JSON.parse(File.binread(manifest)))
    token = repair.preview or exit 1
    File.open(plan, "wx", 0o600) { |file| file.puts(token) }
  in [ "apply", manifest, plan ]
    repair = Outgoing::ArchiveRepair.new(JSON.parse(File.binread(manifest)))
    repair.apply!(File.read(plan).strip)
  in [ "rebuild" ]
    MailRebuild.run!
    puts "complete repaired=#{MailRepair.where(outcome: "repaired").count} unchanged=#{MailRepair.where(outcome: "unchanged").count}"
  in [ "reopen", id ] if id.match?(/\A[1-9]\d*\z/)
    MailRepair.reopen!(id.to_i)
    puts "id=#{id} reopened"
  else
    abort "usage: repair_mail.rb preview|apply MANIFEST PLAN, reopen ID or rebuild"
  end
rescue StandardError, SystemStackError
  abort "mail repair incomplete"
end
