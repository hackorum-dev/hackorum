require "fileutils"
require "json"

module Triage
  module Processor
    class CodexHome < LoginHome
      NoLogin = Class.new(Processor::NoLogin)

      RUNNER = "codex".freeze
      DIR = "codex-home".freeze
      AUTH = "auth.json".freeze
      LOGIN_FILE = AUTH
      CONFIG = "config.toml".freeze
      SECRET_KEYS = %w[access_token refresh_token id_token].freeze
      CONFIG_PATH = Rails.root.join("config/triage/codex.config.toml").to_s
      SESSIONS = "sessions".freeze
      SESSION_FILE = /\Arollout-.*\.jsonl\z/
      # a session file is named for its thread, a UUID
      THREAD_ID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
      FORGET_LIST = "codex-forget".freeze
      MAX_FORGET_BYTES = 65_536

      def initialize(root:, config: CONFIG_PATH, **)
        super(root:, **)
        @config = config.to_s
      end

      def write_config!
        wanted = File.binread(@config)
        target = File.join(path, CONFIG)
        return false if same?(target, wanted)

        HostFile.write(target, wanted)
        true
      end

      def login_argv = %w[codex login --device-auth]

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
        HostFile.locked(forget_list) do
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
      end

      private

      # anything but a regular file is an empty list; lines that are no thread id are dropped
      def read_forget_list
        HostFile.read(forget_list, cap: MAX_FORGET_BYTES).lines.map(&:strip).grep(THREAD_ID).uniq
      rescue HostFile::Error
        []
      end

      # replaces the list, or a link at its name, at once
      def write_forget_list(ids)
        FileUtils.mkdir_p(File.dirname(forget_list))
        HostFile.write(forget_list, ids.map { |id| "#{id}\n" }.join)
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

      def same?(target, wanted)
        stat = File.lstat(target)
        stat.file? && stat.size == wanted.bytesize && File.binread(target) == wanted
      rescue SystemCallError
        false
      end

      def secret_values(data)
        tokens = data["tokens"]
        tokens = {} unless tokens.is_a?(Hash)
        [ *SECRET_KEYS.map { |key| tokens[key] }, data["OPENAI_API_KEY"] ]
      end

      def credentials?(data)
        tokens = data["tokens"]
        filled?(tokens.is_a?(Hash) ? tokens["access_token"] : nil) || filled?(data["OPENAI_API_KEY"])
      end
    end
  end
end
