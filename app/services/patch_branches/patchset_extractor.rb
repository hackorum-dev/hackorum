require "base64"
require "zlib"
require "stringio"

module PatchBranches
  class PatchsetExtractor
    Error = Class.new(StandardError)

    DEGENERATE_BASENAMES = [ "", ".", "..", "/" ].freeze

    WRAPPER_SUFFIX = /\.(?:gz|bz2|txt)\z/i
    PATCH_OR_DIFF_SUFFIX = /\.(?:patch|diff)\z/i
    # Single-pass digit-run scan avoids regex backtracking on long digit strings.
    DIGIT_RUN_SCAN = /\d+-?/
    # git format-patch -v puts the marker at the start; mid-name v<n> tokens
    # are usually subject slugs, not versions.
    SERIES_VERSION = /\Av(\d+)(?=[-._])/i
    LOOSE_VERSION = /(?:\A|[-._])v(\d+)(?=[-._]|\z)/i

    MAX_RAW_CANDIDATES = 500
    MAX_SELECTED_FILES = 100
    MAX_RAW_BYTES = 32 * 1024 * 1024
    MAX_DECOMPRESSED = 32 * 1024 * 1024
    MAX_PATCHES = 250
    MAX_WRAPPER_LAYERS = 4
    MAX_BINARY_PAYLOAD_BYTES = 32 * 1024 * 1024
    EXTRACTION_DEADLINE = 30
    TERM_GRACE = 2.0

    # Streaming fallback with max_length=65536 so a bz2 bomb never expands in Python RAM.
    PYTHON_BZ2_DECOMPRESS = <<~PY.freeze
      import sys, bz2
      d = bz2.BZ2Decompressor()
      out = sys.stdout.buffer
      inp = sys.stdin.buffer
      while True:
          c = inp.read(65536)
          if not c:
              break
          chunk = d.decompress(c, 65536)
          if chunk:
              out.write(chunk)
              out.flush()
          while not d.needs_input and not d.eof:
              chunk = d.decompress(b"", 65536)
              if chunk:
                  out.write(chunk)
                  out.flush()
      sys.exit(0 if d.eof else 1)
    PY

    def self.mbox_content?(content)
      head = content.byteslice(0, 8192).to_s
      head = head.sub(/\A[ \t\r\n]+/, "")
      return true if head.start_with?("From ", ">From ")

      head.each_line.with_index do |line, index|
        return true if line.start_with?("From: ")
        next if index.positive? && line.start_with?(" ", "\t")
        return false unless line.match?(/\A[^:\s]+:/)
      end
      false
    end

    def initialize(message, include_nocfbot: false)
      @message = message
      @include_nocfbot = include_nocfbot
    end

    # Writes the message's patch attachments into dir, returns sorted paths.
    def extract(dir)
      deadline = compute_deadline
      raw_candidates = load_candidates(deadline)
      raise Error, "no patch attachments on message #{@message.id}" if raw_candidates.empty?

      if raw_candidates.size > MAX_RAW_CANDIDATES
        raise Error, "too many candidate patch attachments (#{raw_candidates.size} exceeds limit of #{MAX_RAW_CANDIDATES})"
      end

      patches = select_series(raw_candidates, deadline: deadline)
      if patches.size > MAX_SELECTED_FILES
        raise Error, "too many selected patch files (#{patches.size} exceeds limit of #{MAX_SELECTED_FILES})"
      end

      metadata_raw_bytes = patches.sum { |a| a.byte_size.to_i }
      if metadata_raw_bytes > MAX_RAW_BYTES
        raise Error, "raw patchset size (#{metadata_raw_bytes} bytes) exceeds limit of #{MAX_RAW_BYTES} bytes"
      end

      raw_bytes_used = 0
      decompressed_bytes_used = 0
      total_patches = 0
      binary_scanner = BinaryPatchScanner.new(limit: MAX_BINARY_PAYLOAD_BYTES, deadline: deadline)

      entries = patches.map do |attachment|
        check_deadline!(deadline)
        encoded = fetch_body(attachment)
        if encoded.blank?
          raise Error, "empty attachment body for attachment #{attachment.id} (#{attachment.file_name})"
        end

        raw = Base64.decode64(encoded)
        if raw.empty?
          raise Error, "empty attachment body for attachment #{attachment.id} (#{attachment.file_name})"
        end

        raw_bytes_used += raw.bytesize
        if raw_bytes_used > MAX_RAW_BYTES
          raise Error, "raw patchset size (#{raw_bytes_used} bytes) exceeds limit of #{MAX_RAW_BYTES} bytes"
        end

        name, content, decompressed_bytes_used = unwrap(
          attachment.file_name.to_s, raw,
          decompressed_bytes_used: decompressed_bytes_used,
          deadline: deadline
        )

        total_patches += count_patches(content, deadline: deadline)
        if total_patches > MAX_PATCHES
          raise Error, "patch count (#{total_patches}) exceeds limit of #{MAX_PATCHES}"
        end

        begin
          binary_scanner.scan_string(content)
        rescue BinaryPatchScanner::Error => e
          raise Error, "#{e.message} in #{attachment.file_name}"
        end
        check_deadline!(deadline)

        original_basename = File.basename(name)
        disk_basename = if DEGENERATE_BASENAMES.include?(original_basename) || original_basename.bytesize > 200
          "attachment-#{attachment.id}.patch"
        else
          original_basename
        end
        path = unique_path(dir, disk_basename)
        File.binwrite(path, content)
        check_deadline!(deadline)
        [ sort_key_for(original_basename, File.basename(path)), path ]
      end

      check_deadline!(deadline)
      entries.sort_by(&:first).map(&:last)
    end

    private

    def compute_deadline
      local = GitRepo.monotonic_now + EXTRACTION_DEADLINE
      [ GitRepo.current_deadline, local ].compact.min
    end

    def check_deadline!(deadline)
      return if GitRepo.monotonic_now < deadline

      raise Error, "extraction deadline (#{EXTRACTION_DEADLINE}s) exceeded"
    end

    # Loads only metadata columns when querying the DB so attachment bodies are
    # never eager-loaded all at once. Falls back cleanly if a test stubbed
    # message.attachments directly.
    def load_candidates(deadline)
      rows = metadata_attachments
      rows.select do |attachment|
        check_deadline!(deadline)
        candidate_attachment?(attachment)
      end
    end

    def metadata_attachments
      assoc = @message.respond_to?(:association) ? @message.association(:attachments) : nil
      if assoc && !assoc.loaded?
        # Check if attachments method was stubbed on this instance (e.g. unit specs)
        raw = @message.attachments
        if raw.is_a?(ActiveRecord::Associations::CollectionProxy)
          raw.metadata.order(:id).to_a
        else
          raw.sort_by(&:id)
        end
      else
        @message.attachments.sort_by(&:id)
      end
    end

    def candidate_attachment?(attachment)
      return false if attachment.file_name.blank?
      return false if !@include_nocfbot && attachment.nocfbot?

      if @include_nocfbot && attachment.nocfbot?
        return true if metadata_patch_candidate?(attachment)
        return nocfbot_body_is_patch?(attachment)
      end

      metadata_patch_candidate?(attachment)
    end

    def metadata_patch_candidate?(attachment)
      name_lower = attachment.file_name.downcase.sub(/[._-]*#{Attachment::PATCH_SUBMISSION_EXCLUDE_REGEX}\z/, "")
      return true if Attachment::PATCH_SUBMISSION_EXTENSIONS.any? { |ext| name_lower.end_with?(ext) }
      return true if name_lower.match?(Attachment::PATCH_SUBMISSION_FILENAME_REGEX)

      Attachment::PATCH_SUBMISSION_CONTENT_TYPES.any? { |ct| attachment.content_type&.downcase&.start_with?(ct) }
    end

    def nocfbot_body_is_patch?(attachment)
      return false if attachment.byte_size.to_i > MAX_RAW_BYTES

      encoded = fetch_body(attachment)
      return false if encoded.blank?

      raw = Base64.decode64(encoded)
      raw.start_with?("diff ", "--- ", "*** ", "Index:") ||
        raw.include?("@@") || raw.include?("***************")
    end

    def fetch_body(attachment)
      if attachment.respond_to?(:has_attribute?) && attachment.has_attribute?(:body)
        attachment.body
      elsif attachment.respond_to?(:id) && attachment.id
        Attachment.where(id: attachment.id).pick(:body)
      else
        attachment.body
      end
    end

    # When one message carries several versions of the same series (duplicate
    # series numbers), keep only the highest-version group.
    def select_series(patches, deadline: nil)
      numbered = patches.select do |a|
        check_deadline!(deadline) if deadline
        series_number(a.file_name.to_s)
      end
      return patches unless duplicate_series?(numbered)

      groups = numbered.group_by { |a| series_version(a.file_name.to_s) }
      versions = groups.keys.compact
      if versions.empty?
        raise_ambiguous("duplicate series numbers with no version markers", numbered)
      end

      chosen_version = versions.max
      chosen = groups[chosen_version]
      if duplicate_series?(chosen)
        raise_ambiguous("duplicate series numbers within version group v#{chosen_version}", chosen)
      end

      covered = chosen.map { |a| series_number(a.file_name.to_s) }
      missing = (numbered - chosen).map { |a| series_number(a.file_name.to_s) }.uniq - covered
      if missing.any?
        raise_ambiguous("version group v#{chosen_version} does not cover series #{missing.join(', ')}", numbered)
      end

      loose = (patches - numbered).reject do |a|
        check_deadline!(deadline) if deadline
        version = loose_version(a.file_name.to_s)
        version && version != chosen_version
      end

      chosen + loose
    end

    def duplicate_series?(attachments)
      numbers = attachments.map { |a| series_number(a.file_name.to_s) }
      numbers.uniq.size < numbers.size
    end

    def series_number(name)
      base = File.basename(name)
      MAX_WRAPPER_LAYERS.times do
        break unless base.match?(WRAPPER_SUFFIX)
        base = base.sub(WRAPPER_SUFFIX, "")
      end
      return nil unless base.match?(PATCH_OR_DIFF_SUFFIX)

      base.scan(DIGIT_RUN_SCAN) do |tok|
        next unless tok.end_with?("-")
        digits = tok.chop
        return digits.to_i if (digits.start_with?("0") && digits.length >= 4) || digits.length >= 5
      end
      nil
    end

    def series_version(name)
      File.basename(name)[SERIES_VERSION, 1]&.to_i
    end

    def loose_version(name)
      File.basename(name)[LOOSE_VERSION, 1]&.to_i
    end

    def raise_ambiguous(reason, attachments)
      names = attachments.map(&:file_name).join(", ")
      raise Error, "ambiguous patchset: #{reason} (#{names})"
    end

    def unwrap(name, content, decompressed_bytes_used:, deadline:)
      layers = 0
      decompressed_any = false

      loop do
        check_deadline!(deadline)

        unless name.match?(WRAPPER_SUFFIX)
          unless decompressed_any
            remaining = MAX_DECOMPRESSED - decompressed_bytes_used
            if content.bytesize > remaining
              raise Error, "decompressed patchset size exceeds limit of #{MAX_DECOMPRESSED} bytes"
            end
            decompressed_bytes_used += content.bytesize
          end
          return [ name, content, decompressed_bytes_used ]
        end

        layers += 1
        if layers > MAX_WRAPPER_LAYERS
          raise Error, "wrapper layer limit (#{MAX_WRAPPER_LAYERS}) exceeded for #{name}"
        end

        remaining = MAX_DECOMPRESSED - decompressed_bytes_used
        case name
        when /\.gz\z/i
          content = gunzip(content, max_bytes: remaining, deadline: deadline, name: name)
          decompressed_bytes_used += content.bytesize
          decompressed_any = true
          name = name.sub(/\.gz\z/i, "")
        when /\.bz2\z/i
          content = bunzip2(content, max_bytes: remaining, deadline: deadline)
          decompressed_bytes_used += content.bytesize
          decompressed_any = true
          name = name.sub(/\.bz2\z/i, "")
        when /\.txt\z/i
          name = name.sub(/\.txt\z/i, "")
        end
      end
    end

    def gunzip(content, max_bytes:, deadline:, name:)
      out = +"".b
      gz = Zlib::GzipReader.new(StringIO.new(content))
      begin
        while (chunk = gz.read(65_536))
          check_deadline!(deadline)
          out << chunk
          if out.bytesize > max_bytes
            raise Error, "decompressed #{name} exceeds limit of #{MAX_DECOMPRESSED} bytes"
          end
        end
      ensure
        gz.close rescue nil
      end
      out
    rescue Zlib::Error => e
      raise Error, "decompression failed for #{name}: #{e.message}"
    end

    # Runs a decompressor in its own process group with both byte and time caps.
    def capped_capture(*cmd, input:, max_bytes:, deadline:)
      rem = deadline - GitRepo.monotonic_now
      raise Error, "extraction deadline (#{EXTRACTION_DEADLINE}s) exceeded" if rem <= 0

      in_r, in_w = IO.pipe
      out_r, out_w = IO.pipe
      err_r, err_w = IO.pipe
      in_w.binmode
      out_r.binmode
      err_r.binmode

      pid = Process.spawn(*cmd, pgroup: true, in: in_r, out: out_w, err: err_w)
      in_r.close
      out_w.close
      err_w.close

      in_bytes = input.b
      in_offset = 0
      if in_bytes.empty?
        in_w.close
        in_w = nil
      end

      out = +"".b
      readers = [ out_r, err_r ]
      status = nil
      exceeded = nil

      loop do
        if status.nil?
          reaped = Process.waitpid2(pid, Process::WNOHANG)
          if reaped
            status = reaped.last
            if in_w
              in_w.close unless in_w.closed?
              in_w = nil
            end
          end
        end

        break if status && readers.empty?

        rem = deadline - GitRepo.monotonic_now
        if rem <= 0
          exceeded = :timeout
          break
        end

        writers = in_w ? [ in_w ] : nil
        wait_for = if status
          rem
        elsif readers.empty? && writers.nil?
          [ rem, 0.002 ].min
        else
          [ rem, 0.05 ].min
        end
        ready_r, ready_w, = IO.select(readers, writers, nil, wait_for)

        if ready_w && in_w
          begin
            written = in_w.write_nonblock(in_bytes.byteslice(in_offset, 65_536))
            in_offset += written
            if in_offset >= in_bytes.bytesize
              in_w.close
              in_w = nil
            end
          rescue IO::WaitWritable
            nil
          rescue Errno::EPIPE, IOError
            in_w.close unless in_w.closed?
            in_w = nil
          end
        end

        ready_r&.each do |io|
          loop do
            chunk = io.read_nonblock(65_536, exception: false)
            case chunk
            when :wait_readable
              break
            when nil
              readers.delete(io)
              break
            else
              if io == out_r
                out << chunk
                if out.bytesize > max_bytes
                  exceeded = :size
                  break
                end
              end
            end
          rescue IOError
            readers.delete(io)
            break
          end
          break if exceeded
        end

        break if exceeded
      end

      if exceeded
        kill_group(pid, status)
        if exceeded == :timeout
          raise Error, "decompression timed out (extraction deadline #{EXTRACTION_DEADLINE}s exceeded)"
        end
        raise Error, "decompressed output exceeds limit of #{MAX_DECOMPRESSED} bytes"
      end

      [ out, status ]
    ensure
      [ in_r, in_w, out_r, out_w, err_r, err_w ].each do |io|
        io.close if io && !io.closed?
      rescue IOError
        nil
      end
    end

    def kill_group(pid, status)
      begin
        Process.kill("TERM", -pid)
      rescue Errno::ESRCH
        nil
      end

      grace_end = GitRepo.monotonic_now + TERM_GRACE
      while GitRepo.monotonic_now < grace_end
        if status.nil?
          reaped = Process.waitpid2(pid, Process::WNOHANG)
          status = reaped.last if reaped
        end
        break if status && !group_alive?(pid)
        sleep 0.02
      end

      begin
        Process.kill("KILL", -pid)
      rescue Errno::ESRCH
        nil
      end

      Process.waitpid2(pid) if status.nil?
    rescue Errno::ECHILD
      nil
    end

    def group_alive?(pid)
      Process.kill(0, -pid)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end

    def bunzip2(content, max_bytes:, deadline:)
      out, status = capped_capture("bzip2", "-dc", input: content, max_bytes: max_bytes, deadline: deadline)
      raise Error, "bzip2 -dc failed" unless status.success?
      out
    rescue Errno::ENOENT
      bunzip2_python(content, max_bytes: max_bytes, deadline: deadline)
    rescue SystemCallError => e
      raise Error, "bzip2 spawn failed: #{e.message}"
    end

    def bunzip2_python(content, max_bytes:, deadline:)
      out, status = capped_capture("python3", "-c", PYTHON_BZ2_DECOMPRESS,
                                   input: content, max_bytes: max_bytes, deadline: deadline)
      raise Error, "python3 bz2 fallback failed" unless status.success?
      out
    rescue Errno::ENOENT
      raise Error, "no bzip2 decompressor available (bzip2 and python3 both missing)"
    rescue SystemCallError => e
      raise Error, "python3 spawn failed: #{e.message}"
    end

    def count_patches(content, deadline: nil)
      return 1 unless self.class.mbox_content?(content)

      count = 0
      lines = 0
      content.each_line do |line|
        lines += 1
        check_deadline!(deadline) if deadline && (lines & 1023).zero?
        count += 1 if line.start_with?("From ")
      end
      [ count, 1 ].max
    end

    def unique_path(dir, basename)
      path = File.join(dir, basename)
      return path unless File.exist?(path)

      n = 1
      n += 1 while File.exist?(path = File.join(dir, "#{n}-#{basename}"))
      path
    end

    def sort_key_for(original_basename, disk_basename)
      num = sort_number(original_basename)
      [ num || Float::INFINITY, original_basename, disk_basename ]
    end

    def sort_number(basename)
      return nil unless basename.match?(PATCH_OR_DIFF_SUFFIX)

      basename.scan(DIGIT_RUN_SCAN) do |tok|
        next unless tok.end_with?("-")
        digits = tok.chop
        return digits.to_i if digits.length >= 4
      end
      nil
    end

    # Kept for callers/specs sorting paths directly.
    def sort_patch_files(files)
      files.sort_by do |f|
        basename = File.basename(f)
        [ sort_number(basename) || Float::INFINITY, basename ]
      end
    end
  end
end
