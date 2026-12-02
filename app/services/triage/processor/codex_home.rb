require "fileutils"
require "json"

module Triage
  module Processor
    class CodexHome
      NoLogin = Class.new(Processor::NoLogin)
      Invalid = Class.new(StandardError)

      AUTH = "auth.json".freeze
      CONFIG = "config.toml".freeze
      MAX_AUTH_SIZE = 65_536
      SECRET = /\A[!-~]{20,4096}\z/
      SECRET_KEYS = %w[access_token refresh_token id_token].freeze
      CONFIG_PATH = Rails.root.join("config/triage/codex.config.toml").to_s
      SESSIONS = "sessions".freeze
      SESSION_FILE = /\Arollout-.*\.jsonl\z/
      # a session file is named for its thread, a UUID
      THREAD_ID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
      FORGET_LIST = "codex-forget".freeze
      MAX_FORGET_BYTES = 65_536

      attr_reader :root

      def initialize(root:, config: CONFIG_PATH)
        @root = root.to_s
        @config = config.to_s
      end

      def path
        @path ||= begin
          dir = File.join(root, "codex-home")
          FileUtils.mkdir_p(root)
          Dir.mkdir(dir, 0o700) unless File.symlink?(dir) || File.exist?(dir)
          File.realpath(dir)
        end
      end

      def ensure_login!
        read_auth
        true
      rescue Invalid => e
        raise NoLogin, "codex login #{e.message}, run: task triage-login"
      end

      def write_config!
        wanted = File.binread(@config)
        target = File.join(path, CONFIG)
        return false if same?(target, wanted)

        tmp = File.join(path, ".#{CONFIG}.#{Process.pid}")
        File.open(tmp, File::CREAT | File::EXCL | File::WRONLY | File::NOFOLLOW, 0o600, binmode: true) do |f|
          f.write(wanted)
        end
        File.rename(tmp, target)
        true
      ensure
        FileUtils.rm_f(tmp) if tmp
      end

      def secrets(_job_path = nil)
        values(read_auth)
      rescue Invalid
        []
      end

      def login_argv = %w[codex login --device-auth]

      def build_job_home(_job_path)
        ensure_login!
        write_config!
        true
      end

      def renew_job_token(_job_path)
        ensure_login!
        true
      end

      # -> the session file of the newest day that was written last, or nil; links are never followed
      def newest_session
        day_dirs.each do |day|
          file = session_files(day).max_by { |path, stat| [ stat.mtime, path ] }
          return file.first if file
        end
        nil
      rescue SystemCallError
        nil
      end

      # host-owned: the threads whose session files are still to be removed, one id per line
      def forget_list = File.join(root, "ctl", FORGET_LIST)

      # removes the session files of the thread and of the threads listed before it, but never the newest session
      # file of all: the quota is read from it, and a job's own file usually is the newest when it ends. A thread
      # with a file left stays listed for a later call. -> the removed paths
      def forget_conversation(thread_id)
        ids = read_forget_list
        if thread_id.is_a?(String) && thread_id.match?(THREAD_ID) && !ids.include?(thread_id)
          ids << thread_id
          write_forget_list(ids)
        end
        keep = newest_session
        files = day_dirs.flat_map { |day| session_files(day).map(&:first) }
        removed = []
        left = ids.select do |id|
          mine = files.select { |file| file.end_with?("-#{id}.jsonl") }
          (mine - [ keep ]).each { |file| File.unlink(file) }
          removed.concat(mine - [ keep ])
          mine.include?(keep)
        end
        write_forget_list(left) unless left == ids
        removed
      end

      private

      # anything but a regular file is an empty list; lines that are no thread id are dropped
      def read_forget_list
        text = File.open(forget_list, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
          return [] unless f.stat.file?

          f.read(MAX_FORGET_BYTES).to_s
        end
        text.b.lines.map(&:strip).grep(THREAD_ID).uniq
      rescue Errno::ENOENT, Errno::ELOOP
        []
      end

      # replaces the list, or a link at its name, at once
      def write_forget_list(ids)
        dir = File.dirname(forget_list)
        FileUtils.mkdir_p(dir)
        tmp = File.join(dir, ".#{FORGET_LIST}.#{Process.pid}")
        FileUtils.rm_f(tmp)
        File.open(tmp, File::CREAT | File::EXCL | File::WRONLY | File::NOFOLLOW, 0o600) do |f|
          f.write(ids.map { |id| "#{id}\n" }.join)
          f.fsync
        end
        File.rename(tmp, forget_list)
      ensure
        FileUtils.rm_f(tmp) if tmp
      end

      # sessions/YYYY/MM/DD, newest first
      def day_dirs
        base = File.join(path, SESSIONS)
        return [] unless real_dir?(base)

        sorted_dirs(base).flat_map { |year| sorted_dirs(year).flat_map { |month| sorted_dirs(month) } }
      end

      def sorted_dirs(dir)
        Dir.children(dir).sort.reverse.filter_map do |name|
          entry = File.join(dir, name)
          entry if name.match?(/\A\d+\z/) && real_dir?(entry)
        end
      end

      def session_files(day)
        Dir.children(day).filter_map do |name|
          next unless name.match?(SESSION_FILE)

          file = File.join(day, name)
          stat = File.lstat(file)
          [ file, stat ] if stat.file?
        end
      end

      def real_dir?(dir)
        File.lstat(dir).directory?
      rescue Errno::ENOENT
        false
      end

      def same?(target, wanted)
        stat = File.lstat(target)
        stat.file? && stat.size == wanted.bytesize && File.binread(target) == wanted
      rescue SystemCallError
        false
      end

      def values(data)
        tokens = data["tokens"]
        tokens = {} unless tokens.is_a?(Hash)
        found = SECRET_KEYS.map { |key| tokens[key] }
        found << data["OPENAI_API_KEY"]
        found.select { |v| v.is_a?(String) && v.ascii_only? && v.match?(SECRET) }.uniq
      end

      def read_auth
        file = File.join(path, AUTH)
        stat = File.lstat(file)
        raise Invalid, "auth.json is not a regular file" unless stat.file?
        raise Invalid, "auth.json is too large" if stat.size > MAX_AUTH_SIZE

        bytes = File.open(file, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
          raise Invalid, "auth.json is not a regular file" unless f.stat.file?

          f.read(MAX_AUTH_SIZE + 1).to_s
        end
        raise Invalid, "auth.json is too large" if bytes.bytesize > MAX_AUTH_SIZE

        parse(bytes)
      rescue Errno::ENOENT
        raise Invalid, "auth.json is missing"
      rescue SystemCallError
        raise Invalid, "auth.json is unreadable"
      end

      def parse(bytes)
        data = begin
          raise EncodingError unless bytes.dup.force_encoding(Encoding::UTF_8).valid_encoding?

          JSON.parse(bytes)
        rescue StandardError
          raise Invalid, "auth.json is not valid JSON"
        end
        raise Invalid, "auth.json is not valid JSON" unless data.is_a?(Hash)

        tokens = data["tokens"]
        access = tokens.is_a?(Hash) ? tokens["access_token"] : nil
        raise Invalid, "auth.json has no credentials" unless filled?(access) || filled?(data["OPENAI_API_KEY"])

        data
      end

      def filled?(value) = value.is_a?(String) && !value.empty?
    end
  end
end
