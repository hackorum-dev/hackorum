require "fileutils"

module Triage
  module Processor
    module Turns
      STDERR_TAIL_BYTES = 4000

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

      def self.read_tail(path, bytes)
        return "" unless File.lstat(path).file?

        File.open(path, File::RDONLY | File::NOFOLLOW) do |f|
          f.seek([ f.size - bytes, 0 ].max)
          f.read(bytes).to_s
        end
      rescue SystemCallError
        ""
      end
    end
  end
end
