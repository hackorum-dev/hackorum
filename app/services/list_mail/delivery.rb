# frozen_string_literal: true

module ListMail
  # pglister envelope sender: <list>-owner+M<subscriber>-<mail>@<domain>
  module Delivery
    FORMAT = /\A([^@\s]+)-owner\+m\d+-\d+@([^@\s]+)\z/

    def self.list_for(envelope_sender)
      match = FORMAT.match(envelope_sender.to_s.downcase)
      match && MailingList.email_lookup_index["#{match[1]}@#{match[2]}"]
    end
  end
end
