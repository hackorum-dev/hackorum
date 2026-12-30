require_relative "../config/environment"
require_relative "../app/services/email_ingestor"
require_relative "../lib/import_options"

options = ImportOptions.parse!
mailing_list = MailingList.find_by!(identifier: options[:list])

if ARGV.length != 2
  puts "Usage: #{$PROGRAM_NAME} [options] /path/to/mbox <message-id>"
  exit 1
end

mbox_path = ARGV[0]
target_id = MessageIdNormalizer.normalize(ARGV[1])

if target_id.nil? || target_id.empty?
  puts "ERROR: message-id is blank after normalization"
  exit 1
end

exit 1 unless MboxImport.new(mailing_list, options[:update_existing], target: target_id).run([ mbox_path ])
