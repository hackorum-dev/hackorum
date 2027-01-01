class MailParts
  FilePart = Data.define(:part, :name, :type)
  attr_reader :files, :fallback, :excluded

  def initialize(mail)
    @mail = mail
    @files = []
    @parts = []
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

  # Mail silently drops invalid bytes when decoding base64.
  def self.valid_base64?(source)
    Base64.strict_decode64(source.delete(" \t\r\n"))
    true
  rescue ArgumentError
    false
  end

  def valid_encodings?
    @parts.all? { |part| valid_part?(part) }
  rescue ArgumentError, EncodingError
    false
  end

  def archive_body
    value = if @mail.parts.any?
      body_text(@mail.parts) || body_text(@mail.parts, include_files: true)
    else
      decode(@mail)
    end
    normalize_body(value)
  end

  def single_plain_body?
    return false if file?(@mail)

    leaves = @mail.parts.empty? ? [ @mail ] : body_leaves(@mail.parts)
    leaves.one? && leaves.first.mime_type == "text/plain"
  end

  def non_file_text
    return "" if file?(@mail)
    return normalize_body(decode(@mail)) if @mail.parts.empty?

    leaves = body_leaves(@mail.parts)
    return if leaves.many?

    return "" if leaves.empty?
    return unless %w[text/plain text/html].include?(leaves.first.mime_type)

    normalize_body(body_text(@mail.parts))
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

  # Outgoing mail has at most one body part. Never compare just a prefix.
  def body_leaves(parts)
    parts.flat_map do |part|
      next [] if file?(part)

      part.parts.empty? ? [ part ] : body_leaves(part.parts)
    end
  end

  def valid_part?(part)
    return false unless valid_headers?(part)
    return false unless valid_names?(part[:content_type]) && valid_names?(part[:content_disposition])

    encoding = part.content_transfer_encoding.to_s.downcase
    return false if encoding.present? && !Mail::Encodings.defined?(encoding)
    return false if encoding == "base64" && !self.class.valid_base64?(part.body.raw_source)

    return false if encoding == "quoted-printable" && part.body.raw_source.b.match?(/=(?!\h{2}|\r?\n)/)
    if part.parts.empty? && (part.text? || !file?(part))
      bytes = part.body.decoded.b.force_encoding(part.charset.presence || "UTF-8")
      return false unless bytes.valid_encoding?
      bytes.encode("UTF-8")
    end

    true
  end

  # Check the source before Mail and clean_field replace bad bytes or supply defaults.
  def valid_headers?(part)
    part.header.raw_source.b.split(Mail::Constants::HEADER_SPLIT).each do |line|
      name, value = line.split(":", 2)
      next unless value && %w[subject content-type content-disposition].include?(name.strip.downcase)

      value = value.force_encoding("UTF-8")
      return false unless value.valid_encoding? && !value.include?("\0")
      value.scan(/=\?([^?]+)\?([bq])\?([^?]*)\?=/i) do |charset, encoding, data|
        if encoding.casecmp?("b")
          bytes = Base64.strict_decode64(data)
        else
          return false if data.match?(/=(?!\h{2})/)
          bytes = data.tr("_", " ").unpack1("M")
        end
        return false unless bytes.force_encoding(charset).valid_encoding?
        bytes.encode("UTF-8")
      end
    end
    true
  end

  # ParameterHash#[] replaces invalid bytes. Check the original RFC 2231 segments.
  def valid_names?(field)
    return true unless field.respond_to?(:parameters)

    params = field.parameters
    %w[name filename].all? do |name|
      segments = params.select { |key, _| key.downcase.start_with?("#{name}*") }.sort_by { |key, _| key.split("*", 2).last.to_i }
      next true if segments.empty?

      bytes = +"".b
      charset = "UTF-8"
      segments.each_with_index do |(key, value), index|
        suffix = key.downcase.delete_prefix(name)
        return false unless suffix == "*#{index}" || suffix == "*#{index}*" || (suffix == "*" && segments.one?)

        if suffix.end_with?("*")
          if index.zero?
            charset, _, value = value.split("'", 3)
            return false unless value && charset.present?
          end
          return false if value.match?(/%(?!\h{2})/)
          value = value.b.gsub(/%(\h{2})/) { $1.hex.chr }
        end
        bytes << value.b
      end
      bytes.force_encoding(charset).valid_encoding? && bytes.encode("UTF-8") == params[name]
    end
  end

  def normalize_body(body)
    text = body.to_s.dup
    return MailParts.text(text).gsub(/\r\n?/, "\n") if text.encoding == Encoding::BINARY

    text.encode!("UTF-8", invalid: :replace, undef: :replace, replace: "?")
    text.delete!("\000")
    text.gsub!("\r\n", "\n")
    text.gsub!("\r", "\n")
    text
  end

  def body_text(parts, include_files: false)
    %i[plain html broken].each do |kind|
      text = part_text(parts, kind, include_files)
      return text if text
    end
    nil
  end

  def part_text(parts, kind, include_files)
    parts.each do |part|
      next if !include_files && file?(part)

      text = if part.parts.any?
        part_text(part.parts, kind, include_files)
      elsif kind == :plain && part.mime_type == "text/plain"
        decode(part)
      elsif kind == :html && part.mime_type == "text/html"
        Nokogiri::HTML(decode(part)).text.strip
      elsif kind == :broken && part.multipart?
        decode(part)
      end
      return text if text.present?
    end
    nil
  end

  def collect(parts)
    parts.each do |part|
      @parts << part
      self.class.clean_field(part, :content_type)
      self.class.clean_field(part, :content_disposition)
      type = self.class.text(part[:content_type]&.decoded).presence || "application/octet-stream"
      if type.match?(%r{\A(application/(pgp-signature|x-pkcs7-signature)|text/x-vcard)\b}i)
        @excluded = true
        next
      end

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
