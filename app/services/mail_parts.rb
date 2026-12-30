class MailParts
  FilePart = Data.define(:part, :name, :type)
  attr_reader :files, :fallback

  def initialize(mail)
    @files = []
    collect([ mail ])
  end

  def self.text(value)
    value.to_s.dup.force_encoding("UTF-8").scrub.delete("\0")
  end

  def self.clean_field(part, key, nul: "")
    raw = part[key]&.unparsed_value
    return unless raw
    clean = raw.dup.force_encoding("UTF-8").scrub.gsub("\0", nul)
    if key == :content_disposition && !clean.ascii_only?
      # Consume an unterminated quoted value once, even with many escaped quotes.
      clean.gsub!(/"(?:[^"\\]|\\.)*"?|(;\s*filename\s*=\s*)([^";\s][^";]*)/i) do
        next $& unless $1
        prefix, name = $1, $2.rstrip
        name.ascii_only? ? $& : %(#{prefix}"#{name}")
      end
    end
    if raw.b != clean.b || (!raw.ascii_only? && raw.encoding != Encoding::UTF_8)
      part[key] = nil
      part[key] = clean
    end
  end

  def file?(part)
    part.mime_type == "message/rfc822" || part.content_disposition.to_s.match?(/\Aattachment\b/i) || part.attachment?
  end

  def decode(part, binary: false)
    encoding = part.content_transfer_encoding.to_s.downcase
    if encoding.present? && !Mail::Encodings.defined?(encoding)
      @fallback = true
      part.body.raw_source
    else
      return part.body.raw_source if part.multipart? && part.parts.empty?
      binary && !(part.text? && part.charset.present?) ? part.body.decoded : part.decoded
    end
  end

  def save_to(message)
    files.each do |file|
      Attachment.create!(message: message, file_name: file.name, content_type: file.type,
        body: Base64.encode64(decode(file.part, binary: true)), defer_patch_index: true)
    end
    message.recompute_patch_submission! if files.any?
    message.recompute_patch_paths!
  end

  private

  def collect(parts)
    parts.each do |part|
      self.class.clean_field(part, :content_type)
      self.class.clean_field(part, :content_disposition)
      type = self.class.text(part[:content_type]&.decoded).presence || "application/octet-stream"
      next if type.match?(%r{\A(application/(pgp-signature|x-pkcs7-signature)|text/x-vcard)\b}i)

      attached_mail = part.mime_type == "message/rfc822"
      if file?(part)
        raise ArgumentError, "too many attachments" if files.size >= PatchPathExtractor::MAX_FILES

        name = self.class.text(part.filename).presence || "attachment-#{files.size + 1}"
        files << FilePart.new(part, name, type)
      end
      collect(attached_mail ? [ Mail.new(decode(part, binary: true)) ] : part.parts)
    end
  end
end
