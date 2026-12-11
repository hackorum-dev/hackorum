require "fileutils"
require "json"

module Triage
  module Processor
    module Turns
      STDERR_TAIL_BYTES = 4000
      MAX_LINE_BYTES = 5 * 1024 * 1024
      INSTRUCTIONS = "Your instructions are the file README.md in it: read it first and follow it. Your final answer is " \
                     "the result object the schema describes.".freeze

      Result = Struct.new(
        :exit_code, :timed_out, :aborted, :usage, :command, :failure_kind, :error_message,
        :conversation_id, :structured_output, :had_model_output, :duration_s, :denied, :commands, keyword_init: true
      )

      # the agent's other directories can pass for its working directory, so every message names it
      def self.where(job_dir) = "Your working directory is #{job_dir}."

      def self.minutes(seconds) = [ seconds.to_i / 60, 1 ].max

      def self.sanitize(text)
        text.to_s.dup.force_encoding(Encoding::UTF_8).scrub.delete("\0")
      end

      def self.stderr_tail(path) = sanitize(read_tail(path, STDERR_TAIL_BYTES))

      def self.read_tail(path, bytes)
        HostFile.read(path, cap: bytes, tail: true)
      rescue HostFile::Error
        ""
      end

      # the JSON objects of an events file, one per line; other lines and lines over MAX_LINE_BYTES are skipped
      def self.each_event(path)
        File.open(path, File::RDONLY | File::NOFOLLOW) do |f|
          skipping = false
          while (line = f.gets("\n", MAX_LINE_BYTES + 1))
            complete = line.end_with?("\n")
            if skipping || line.bytesize > MAX_LINE_BYTES
              skipping = !complete
              next
            end
            event = decode(line)
            yield event if event
          end
        end
      rescue SystemCallError
        nil
      end

      def self.decode(line)
        event = JSON.parse(line.force_encoding(Encoding::UTF_8).scrub)
        event.is_a?(Hash) ? event : nil
      rescue StandardError
        nil
      end
      private_class_method :decode

      def self.count(value) = value.is_a?(Integer) && value > 0 ? value : 0

      def self.string(value) = value.is_a?(String) ? value : nil

      # -> the real paths of both, the proxy dir created; the box mounts them at the given paths and bwrap takes only
      # real ones: a link in a path would leave it visible
      def self.hidden_paths(home_path, proxy_dir)
        FileUtils.mkdir_p(proxy_dir)
        [ home_path, proxy_dir ].map(&:to_s).map do |path|
          real = File.realpath(path)
          raise ArgumentError, "#{path} is not a real path" unless real == path
          real
        end
      end

      # any kind of entry; a directory goes with its content, links are removed, never followed
      def self.remove_entry(path)
        File.lstat(path).directory? ? FileUtils.rm_r(path) : File.unlink(path)
      rescue Errno::ENOENT
        nil
      end

      # the agent's CLI reads the schema outside its sandbox, and the job dir's copy may now be a link the agent left
      def self.restore_schema(paths)
        data = File.binread(Unpacker.schema_copy(paths))
        target = File.join(paths.job_dir, Unpacker::SCHEMA_FILE)
        remove_entry(target)
        File.open(target, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o644, binmode: true) do |f|
          f.write(data)
        end
      end
    end
  end
end
