module Outgoing
  # The submitted MIME and the delivery must go through the same archive decoder.
  class EchoContent
    def self.expected(message)
      if OutgoingAttempt.connection.data_source_exists?(:outgoing_attempts)
        attempt = OutgoingAttempt.find_by(message_id: message.id)
        return attempt.content if attempt
      end
      legacy(message)
    end

    def self.legacy(message)
      files = message.attachments.order(:id).limit(PatchPathExtractor::MAX_FILES + 1).to_a
      return if files.size > PatchPathExtractor::MAX_FILES
      return if files.any? { |file| file.file_name.blank? || file.body.blank? || !MailParts.valid_base64?(file.body) }

      mail = Mail.new
      mail.subject = message.subject
      MessageBuilder.add_parts(mail, message.body, files)
      submitted(mail.encoded, files.size)
    end

    def self.submitted(encoded, count)
      mail = Mail.new(encoded)
      parts = MailParts.new(mail)
      from_mail(mail, parts) if parts.files.size == count
    end

    def self.from_mail(mail, parts)
      return if parts.excluded || !parts.valid_encodings?

      MailParts.clean_field(mail, :subject)
      subject = MailParts.text(mail.subject).strip.downcase
      return unless mail[:subject]

      subject = subject.presence&.sub(/\A(?:(?:re|aw|fwd):[[:space:]]*)+/, "")
      text = parts.non_file_text&.sub(/\n+\z/, "")
      files = parts.files.map do |file|
        return if file.part.filename.blank?

        type = file.type.partition(";").first.strip.downcase
        raw_type = file.part[:content_type]&.unparsed_value.to_s.partition(";").first.strip
        return unless raw_type.casecmp?(type) && type.match?(Drafts::AttachmentAdder::MEDIA_TYPE)

        bytes = parts.decode(file.part, binary: true).b
        bytes = bytes.gsub(/\r\n?/, "\n") if type.start_with?("text/")
        Digest::SHA256.hexdigest([ file.name, type, Digest::SHA256.hexdigest(bytes) ].to_json)
      end
      return if parts.fallback

      { "subject" => subject && Digest::SHA256.hexdigest(subject), "text" => text && Digest::SHA256.hexdigest(text),
        "files" => files, "blank" => text.blank? }
    end

    def self.differences(expected, actual)
      return [ :evidence ] unless expected && actual

      errors = []
      errors << :files if expected.fetch("files") != actual.fetch("files")
      errors << :subject if !actual["subject"] || expected.fetch("subject") != actual.fetch("subject")
      errors << :text if !actual["text"] || expected.fetch("text") != actual.fetch("text") ||
        (actual.fetch("blank") && actual.fetch("files").empty?)
      errors
    end
  end
end
