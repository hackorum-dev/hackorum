module Outgoing
  # The submitted MIME and the delivery must go through the same archive decoder.
  class EchoContent
    def self.expected(message)
      if OutgoingAttempt.connection.data_source_exists?(:outgoing_attempts)
        attempt = OutgoingAttempt.find_by(message_id: message.id)
        return for_attempt(attempt) if attempt
      end
      legacy(message)
    end

    def self.for_attempt(attempt)
      content = attempt.content
      return content unless content && content["text"] && !content.key?("wrapping")

      if attempt.message_id
        message = Message.pending.find_by(id: attempt.message_id)
        rebuilt = legacy(message) if message
        return content.merge("wrapping" => rebuilt["wrapping"]) if rebuilt && rebuilt["text"] == content["text"]
      end

      drafts = OutgoingDraft.none
      drafts = OutgoingDraft.where(id: attempt.draft_id) if attempt.draft_id
      drafts = drafts.or(OutgoingDraft.where(sent_message_id: attempt.message_id)) if attempt.message_id
      drafts.each do |draft|
        files = draft.draft_attachments.order(:id).limit(PatchPathExtractor::MAX_FILES + 1).to_a
        rebuilt = rebuild(draft, files)
        return content.merge("wrapping" => rebuilt["wrapping"]) if rebuilt && rebuilt["text"] == content["text"]
      end
      content
    end

    def self.legacy(message)
      files = message.attachments.order(:id).limit(PatchPathExtractor::MAX_FILES + 1).to_a
      rebuild(message, files)
    end

    def self.rebuild(message, files)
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
      return unless parts.files.size == count

      content = from_mail(mail, parts)
      if (plain = content&.delete(:plain))
        content["wrapping"] = LineWrapping.evidence(plain)
      end
      content
    end

    def self.from_mail(mail, parts)
      return if parts.excluded || !parts.valid_encodings?

      MailParts.clean_field(mail, :subject)
      subject = MailParts.text(mail.subject).strip.downcase
      return unless mail[:subject]

      subject = subject.presence&.sub(/\A(?:(?:re|aw|fwd):[[:space:]]*)+/, "")
      text = parts.non_file_text&.sub(/(?<!\n)\n+\z/, "")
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

      content = { "subject" => subject && Digest::SHA256.hexdigest(subject), "text" => text && Digest::SHA256.hexdigest(text),
        "files" => files, "blank" => text.blank? }
      content[:plain] = text if text && parts.single_plain_body?
      content
    end

    def self.differences(expected, actual, wrapping: true, competitor: false)
      return [ :evidence ] unless expected && actual

      errors = []
      errors << :files if expected.fetch("files") != actual.fetch("files")
      errors << :subject if !actual["subject"] || expected.fetch("subject") != actual.fetch("subject")
      errors << :text unless text_matches?(expected, actual, wrapping, competitor)
      errors
    end

    def self.text_matches?(expected, actual, wrapping, competitor)
      return false unless actual["text"] && expected["text"]
      return false if actual.fetch("blank") && actual.fetch("files").empty?
      return true if expected["text"] == actual["text"]
      return false unless wrapping && actual[:plain].present? && !expected["blank"]

      # An unrecoverable older attempt can veto a different send, never prove one.
      return competitor unless expected["wrapping"]

      LineWrapping.matches?(expected["wrapping"], actual[:plain])
    end
  end
end
