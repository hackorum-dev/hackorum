require "zlib"

class PatchPathExtractor
  DIFF_PATH_PATTERNS = [
    /^diff --git a\/(\S+) b\/\S+/,
    /^Index: (\S+)/,
    /^\+\+\+ (\S+)/,
    /^--- (\S+)/,
    /^\*\*\* (\S+)/
  ].freeze

  # bare "--- " lines happen in prose; demand real diff structure
  INLINE_DIFF_RE = /(?:\A|\n)(?:diff --git |Index: |\*\*\* .*\n--- .*\n\*{4}|--- .*\n\+\+\+ )/

  PATCHISH_NAME_RE = /\.(patch|diff|gz)/i
  PATCHISH_TYPE_RE = /diff|patch/i
  GZIP_NAME_RE = /\.(gz|tgz)\z/i

  # keep in sync with INLINE_DIFF_RE
  INLINE_DIFF_SQL_RE = '(^|\n)(diff --git |Index: |\*\*\* .*\n--- .*\n\*\*\*\*|--- .*\n\+\+\+ )'

  def self.call(message)
    new(message).paths
  end

  def self.backfill(from:, to:, io: $stderr)
    scope = Message.where(created_at: from..to)
    candidates = scope.where(id: Attachment.where(
                    "file_name ~* ? OR content_type ~* ?",
                    PATCHISH_NAME_RE.source, PATCHISH_TYPE_RE.source).select(:message_id))
                      .or(scope.where(is_patch_submission: true))
                      .or(scope.where("body ~ ?", INLINE_DIFF_SQL_RE))
    total = candidates.count
    done = 0
    candidates.find_each(batch_size: 200) do |msg|
      begin
        msg.recompute_patch_paths!
      rescue StandardError
        io.puts("backfill: failed message #{msg.id}")
        raise
      end
      done += 1
      io.puts("backfill: #{done}/#{total}") if (done % 500).zero?
    end
    io.puts("backfill: done #{done}/#{total}")
  end

  MAX_BYTES = 64.megabytes
  MAX_FILES = 128
  MAX_PATHS = 4096

  def self.paths_from_text(text, paths = {})
    collect_lines(text, paths)
    paths.keys
  end

  def self.collect_lines(text, paths)
    text.each_line do |line|
      break if paths.size >= MAX_PATHS
      match = nil
      DIFF_PATH_PATTERNS.each do |pattern|
        match = pattern.match(line)
        break if match
      end
      next unless match

      path = normalize(match[1])
      paths[path] = true if path
    end
  end

  def self.normalize(path)
    return if path.bytesize > 1024 || path.include?("\0")
    p = path.dup.force_encoding(Encoding::UTF_8)
    p = p.scrub("?")
    return if p.bytesize > 1024
    p = p.sub(%r{\A[ab]/}, "").sub(%r{\A\./}, "")
    if (m = p.match(%r{(?:\A|/)((?:src|contrib|doc|config)/.*)\z}))
      p = m[1]
    end
    return nil if p == "/dev/null" || p.empty?
    return nil unless p.match?(%r{[/.]})
    return nil if p.match?(/\A\d+(,\d+)?\z/)
    p
  end

  def initialize(message)
    @message = message
  end

  def paths
    @remaining = MAX_BYTES
    found = {}
    @message.attachments.metadata.order(:id).limit(MAX_FILES).each do |att|
      break if @remaining.zero? || found.size >= MAX_PATHS
      next unless patchish?(att)

      scan(att, found)
    end
    if @remaining.positive? && found.size < MAX_PATHS
      body = take(@message.body.to_s)
      self.class.paths_from_text(body, found) if body.match?(INLINE_DIFF_RE)
    end
    found.keys
  end

  private

  def take(input)
    length = [ input.bytesize, @remaining ].min
    @remaining -= length
    text = input.byteslice(0, length).b
    length < input.bytesize ? complete_lines(text) : text
  end

  def complete_lines(text)
    text.byteslice(0, (text.rindex("\n") || -1) + 1)
  end

  def patchish?(att)
    att.patch_submission_candidate? ||
      att.file_name.to_s.match?(PATCHISH_NAME_RE) ||
      att.content_type.to_s.match?(PATCHISH_TYPE_RE)
  end

  # Fetch Base64 in slices and keep incomplete groups between reads.
  class AttachmentReader
    def initialize(id, max_chunk)
      @max_chunk = max_chunk
      @row = Attachment.where(id: id)
      @offset = 1
      @encoded = +"".b
      @decoded = +"".b
    end

    def read(length)
      needed = ((length - @decoded.size + 2) / 3) * 4
      while !@done && @encoded.size < needed
        size = @max_chunk
        chunk = @row.pick(Arel.sql("substring(body from #{@offset} for #{size})")).to_s
        @offset += chunk.size
        @done = chunk.size < size
        @encoded << chunk.delete(" \r\n\t")
      end
      @decoded << Base64.decode64(@encoded.slice!(0, needed)) if needed.positive?
      @decoded.slice!(0, length) unless @decoded.empty?
    end

    def eof?
      @done && @encoded.empty? && @decoded.empty?
    end
  end

  def scan(att, found)
    compressed = att.file_name.to_s.match?(GZIP_NAME_RE)
    limit = compressed ? 1.megabyte : [ @remaining * 2, 1.megabyte ].min
    input = AttachmentReader.new(att.id, limit)
    paths = found.dup
    if compressed
      Zlib::GzipReader.wrap(input) { |gzip| scan_lines(input, gzip, paths) }
    else
      scan_lines(input, nil, paths)
    end
    found.replace(paths)
  rescue Zlib::Error, EOFError
    nil
  end

  def scan_lines(input, gzip, paths)
    # Enough for a diff marker and a 1024-byte path, even on an unterminated line.
    line = +"".b
    until @remaining.zero? || paths.size >= MAX_PATHS
      size = [ @remaining, 16384 ].min
      chunk = gzip ? gzip.readpartial(size) : input.read(size)
      break unless chunk
      @remaining -= chunk.bytesize
      chunk.b.each_line do |fragment|
        line << fragment.byteslice(0, 2048 - line.size)
        next unless fragment.end_with?("\n")
        self.class.collect_lines(line, paths)
        line.clear
        break if paths.size >= MAX_PATHS
      end
      break if gzip&.eof?
    end
    self.class.collect_lines(line, paths) if (gzip || input).eof?
  end
end
