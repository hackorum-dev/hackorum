# frozen_string_literal: true

require "net/imap"

module ListMail
  # Looks through the refused mail and imports one of it by hand.
  class RefusedFolder
    class Error < StandardError; end
    Entry = Data.define(:uid, :received_at, :envelope_sender, :server, :from, :subject)

    def initialize(client: nil, ingestor: EmailIngestor.new)
      @client = client || Imap::Client.new
      @ingestor = ingestor
    end

    def entries
      with_folder do
        rows = []
        last = 0
        while (uids = @client.uids_after(last)).present?
          rows.concat(uids.filter_map { |uid| entry(uid) })
          last = uids.last
        end
        rows
      end
    end

    # Saves the import before the move. If the move fails, the next run finds the message and only moves the mail.
    def accept(uid, mailing_list)
      with_folder do
        raw = @client.uid_peek(uid)&.fetch(:raw)
        raise Error, "no mail #{uid} in #{REFUSED}" unless raw

        message = import(raw, mailing_list)
        move(uid)
        message
      end
    end

    private

    def with_folder
      @client.connect!
      raise Error, "no folder #{REFUSED}, nothing was refused yet" unless @client.folder?(REFUSED)

      @client.select_mailbox(REFUSED)
      yield
    ensure
      @client.disconnect!
    end

    def import(raw, mailing_list)
      raise Error, "not imported, the mail has no Message-ID" unless IncomingMail.new(raw).message_id

      message = ActiveRecord::Base.transaction do
        @ingestor.ingest_raw(raw, mailing_list: mailing_list, trust_date: true, trusted_author: false)
      end
      message || raise(Error, "not imported, the mail has no Message-ID")
    rescue Error
      raise
    rescue => e
      raise Error, "not imported: #{e.class}"
    end

    def move(uid)
      raise Error, "imported, move unconfirmed" unless @client.move(uid, ACCEPTED)
    rescue Net::IMAP::Error, IOError, SystemCallError => e
      raise Error, "imported, but still in #{REFUSED}, run it again: #{e.class}"
    end

    def entry(uid)
      data = @client.uid_peek(uid, "HEADER") or return
      mail = IncomingMail.new(data[:raw])
      MailParts.clean_field(mail.mail, :subject)
      Entry.new(uid: uid, received_at: data[:received_at], envelope_sender: printable(mail.envelope_sender),
                server: printable(mail.sending_server), from: printable(mail.headers("From").join(", ")),
                subject: printable(mail.mail.subject))
    end

    def printable(text)
      text.to_s.dup.force_encoding(Encoding::UTF_8).scrub.gsub(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]+/, " ").strip
    end
  end
end
