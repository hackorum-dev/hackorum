require_relative "../config/environment"
require_relative "../app/services/email_ingestor"
require_relative "../lib/import_options"

options = ImportOptions.parse!
mailing_list = MailingList.find_by!(identifier: options[:list])

exit 1 unless MboxImport.new(mailing_list, options[:update_existing]).run(ARGV)
