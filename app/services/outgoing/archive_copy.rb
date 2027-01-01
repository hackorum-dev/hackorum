module Outgoing
  class ArchiveCopy
    attr_reader :incoming, :parts, :position

    def initialize(raw, position)
      @position = position
      @incoming = ListMail::IncomingMail.new(raw)
      @parts = MailParts.new(incoming.mail)
    end

    def mismatch(message, selected:)
      return :id unless incoming.headers("Message-ID").one? && id == MessageIdNormalizer.normalize(message.message_id)
      return :ambiguous unless OutgoingAttempt.messages(id).ids == [ message.id ]
      return :sender unless incoming.headers("From").one? && incoming.from_addresses.one? &&
        incoming.from_addresses.first.casecmp?(message.sender.email)

      parent = MessageIdNormalizer.normalize(message.reply_to_message_id)
      return :parent unless incoming.headers("In-Reply-To").one? && parent.present? &&
        parent == MessageIdNormalizer.normalize(mail.in_reply_to)
      return :date unless incoming.within_send_window?(message.sent_at || message.created_at)
      return :subject unless incoming.headers("Subject").one?

      actual = EchoContent.from_mail(mail, parts)
      return :evidence unless actual
      errors = if delivered?(message)
        archive_differences(message)
      else
        EchoContent.differences(EchoContent.legacy(message), actual, wrapping: false)
      end
      errors -= [ :text, :subject ] if selected
      errors.first
    end

    def signature
      files = parts.files.map { |f| [ f.name, f.type, parts.decode(f.part, binary: true).b ] }
      Digest::SHA256.hexdigest(Marshal.dump([ subject, mail.date.utc, parts.archive_body,
        incoming.headers("To"), incoming.headers("Cc"), files ]))
    end

    def changes(message)
      fields = []
      fields << "date" if message.created_at != mail.date.utc
      fields << "subject" if message.subject != subject
      fields << "body" if message.body != parts.archive_body
      fields << "files" if parts.files.any?
      fields << "recipients" if mail[:to] || mail[:cc]
      fields
    end

    def apply!(message, echoes:)
      if (attempt = OutgoingAttempt.find_by(message_id: message.id))
        OutgoingAttempt.settle!(attempt.rfc_message_id)
      else
        settle_retry(echoes)
        # A later preflight must not reconstruct the submission from corrected fields.
        if message.sent_at && message.sent_at >= 30.days.ago
          OutgoingAttempt.create!(rfc_message_id: id, message_id: message.id, returned_at: Time.current,
            content: EchoContent.legacy(message))
        end
      end
      EmailIngestor.new.repair!(message, incoming, parts, [ mail.date.utc, Time.current ].min)
    end

    private

    # An older worker can retry an uncertain submission without linking the reservation.
    def settle_retry(echoes)
      attempts = OutgoingAttempt.for_id(id)
      return if attempts.where.not(message_id: nil).exists?

      attempts.where(returned_at: nil).lock.each do |attempt|
        next unless echoes.any? { |echo| echo.matches_attempt?(attempt, wrapping: false) }

        return OutgoingAttempt.settle!(id)
      end
    end

    def mail = incoming.mail
    def subject = MailParts.text(mail.subject).presence || "No title"
    def id = MessageIdNormalizer.normalize(incoming.message_id)

    def delivered?(message)
      return false unless OutgoingAttempt.connection.data_source_exists?(:outgoing_attempts)

      # A verified replay after rollback can settle a submission without correcting the archive.
      attempt = OutgoingAttempt.find_by(message_id: message.id)
      return false unless attempt&.returned_at
      return true unless attempt.submitted_at && MailRepair.connection.data_source_exists?(:mail_repairs)

      MailRepair.exists?(message_id: message.id, outcome: %w[confirmed repaired])
    end

    def normalized(body) = body.gsub(/\r\n?/, "\n").sub(/\n+\z/, "")

    def archive_differences(message)
      files = message.attachments.order(:id).to_a
      return [ :files ] unless files.size == parts.files.size
      files.zip(parts.files).each do |stored, file|
        type = file.type.partition(";").first.strip.downcase
        return [ :files ] unless stored.file_name == file.name && stored.content_type.to_s.partition(";").first.strip.casecmp?(type)
        return [ :files ] unless stored.body.present? && MailParts.valid_base64?(stored.body)

        bytes = parts.decode(file.part, binary: true).b
        old = stored.decoded_body.b
        if type.start_with?("text/")
          bytes = bytes.gsub(/\r\n?/, "\n")
          old = old.gsub(/\r\n?/, "\n")
        end
        return [ :files ] unless old == bytes
      end
      errors = []
      errors << :subject unless message.subject == subject
      errors << :text unless normalized(message.body) == normalized(parts.archive_body)
      errors
    end
  end
end
