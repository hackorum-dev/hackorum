require "fileutils"
require "json"

module Triage
  module Processor
    class ClaudeHome
      NoLogin = Class.new(Processor::NoLogin)
      Invalid = Class.new(StandardError)

      CREDENTIALS = ".credentials.json".freeze
      MAX_CREDENTIALS_SIZE = 65_536
      SECRET = /\A[!-~]{20,4096}\z/
      SECRET_KEYS = %w[accessToken refreshToken].freeze
      CLI_ENV = %w[
        DISABLE_AUTOUPDATER=1 DISABLE_TELEMETRY=1 DISABLE_ERROR_REPORTING=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
        ENABLE_CLAUDEAI_MCP_SERVERS=false CLAUDE_CODE_DISABLE_BUNDLED_SKILLS=1 CLAUDE_CODE_DISABLE_AUTO_MEMORY=1
      ].freeze
      LIMITS_FILE = "claude-limits.json".freeze
      MAX_LIMITS_SIZE = 65_536
      SESSION_ID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

      attr_reader :root

      def initialize(root:)
        @root = root.to_s
      end

      def path
        @path ||= begin
          dir = File.join(root, "claude-home")
          FileUtils.mkdir_p(root)
          Dir.mkdir(dir, 0o700) unless File.symlink?(dir) || File.exist?(dir)
          File.realpath(dir)
        end
      end

      def limits_file = File.join(root, "ctl", LIMITS_FILE)

      # merges the turn's rate_limit_info hashes into the limits file; false when it cannot be written
      def record_limits(infos)
        updates = limit_updates(infos)
        return true if updates.empty?

        write_limits(limits.merge(updates))
        true
      rescue SystemCallError, JSON::JSONError
        false
      end

      def limits
        stat = File.lstat(limits_file)
        return {} unless stat.file? && stat.size <= MAX_LIMITS_SIZE

        bytes = File.open(limits_file, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
          f.stat.file? ? f.read(MAX_LIMITS_SIZE + 1).to_s : ""
        end
        return {} if bytes.bytesize > MAX_LIMITS_SIZE

        data = JSON.parse(bytes.force_encoding(Encoding::UTF_8))
        data.is_a?(Hash) ? data.select { |type, entry| type.is_a?(String) && entry.is_a?(Hash) } : {}
      rescue SystemCallError, JSON::ParserError, EncodingError
        {}
      end

      def ensure_login!
        read_credentials
        true
      rescue Invalid => e
        raise NoLogin, "claude login #{e.message}, run: task triage-login"
      end

      def secrets(_job_path = nil)
        values(read_credentials)
      rescue Invalid
        []
      end

      def login_argv = [ "env", *CLI_ENV, "claude", "auth", "login" ]

      def build_job_home(_job_path)
        ensure_login!
        true
      end

      def renew_job_token(_job_path)
        ensure_login!
        true
      end

      # removes the conversation's transcript, its directory and its session-env; links are never followed
      # -> the removed paths
      def forget_conversation(id)
        return [] unless id.is_a?(String) && id.match?(SESSION_ID)

        removed = []
        projects = File.join(path, "projects")
        if real_dir?(projects)
          Dir.children(projects).each do |name|
            project = File.join(projects, name)
            next unless real_dir?(project)

            [ "#{id}.jsonl", id ].each do |entry|
              target = File.join(project, entry)
              next unless File.exist?(target) || File.symlink?(target)

              Turns.remove_entry(target)
              removed << target
            end
            remove_if_empty(project)
          end
        end
        env = File.join(path, "session-env", id)
        if real_dir?(File.dirname(env)) && (File.exist?(env) || File.symlink?(env))
          Turns.remove_entry(env)
          removed << env
        end
        removed
      rescue Errno::ENOENT
        removed || []
      end

      private

      def limit_updates(infos)
        Array(infos).grep(Hash).each_with_object({}) do |info, updates|
          windows = info["unifiedWindows"]
          windows = {} unless windows.is_a?(Hash)
          [ [ info["rateLimitType"], info ], *windows.to_a ].each do |type, raw|
            entry = limit_entry(raw) or next
            updates[type] = entry if type.is_a?(String)
          end
        end
      end

      def limit_entry(raw)
        return unless raw.is_a?(Hash)

        used, reset, status = raw.values_at("utilization", "resetsAt", "status")
        return unless reset.is_a?(Integer) && status.is_a?(String)

        if used.is_a?(Numeric) && used.to_f.finite? then used = used.to_f
        elsif status == "rejected" then used = nil
        else return
        end
        { "utilization" => used, "resets_at" => reset, "status" => status }
      end

      def write_limits(data)
        dir = File.dirname(limits_file)
        FileUtils.mkdir_p(dir)
        tmp = File.join(dir, ".#{LIMITS_FILE}.#{Process.pid}")
        FileUtils.rm_f(tmp)
        File.open(tmp, File::CREAT | File::EXCL | File::WRONLY | File::NOFOLLOW, 0o600) do |f|
          f.write(JSON.generate(data))
          f.fsync
        end
        File.rename(tmp, limits_file)
      ensure
        FileUtils.rm_f(tmp) if tmp
      end

      def remove_if_empty(dir)
        Dir.rmdir(dir) if Dir.empty?(dir)
      rescue Errno::ENOTEMPTY, Errno::ENOENT
        nil
      end

      def real_dir?(dir)
        File.lstat(dir).directory?
      rescue Errno::ENOENT
        false
      end

      def values(data)
        oauth = data["claudeAiOauth"]
        oauth = {} unless oauth.is_a?(Hash)
        SECRET_KEYS.map { |key| oauth[key] }.select { |v| v.is_a?(String) && v.ascii_only? && v.match?(SECRET) }.uniq
      end

      def read_credentials
        file = File.join(path, CREDENTIALS)
        stat = File.lstat(file)
        raise Invalid, "#{CREDENTIALS} is not a regular file" unless stat.file?
        raise Invalid, "#{CREDENTIALS} is too large" if stat.size > MAX_CREDENTIALS_SIZE

        bytes = File.open(file, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
          raise Invalid, "#{CREDENTIALS} is not a regular file" unless f.stat.file?

          f.read(MAX_CREDENTIALS_SIZE + 1).to_s
        end
        raise Invalid, "#{CREDENTIALS} is too large" if bytes.bytesize > MAX_CREDENTIALS_SIZE

        parse(bytes)
      rescue Errno::ENOENT
        raise Invalid, "#{CREDENTIALS} is missing"
      rescue SystemCallError
        raise Invalid, "#{CREDENTIALS} is unreadable"
      end

      def parse(bytes)
        data = begin
          raise EncodingError unless bytes.dup.force_encoding(Encoding::UTF_8).valid_encoding?

          JSON.parse(bytes)
        rescue StandardError
          raise Invalid, "#{CREDENTIALS} is not valid JSON"
        end
        raise Invalid, "#{CREDENTIALS} is not valid JSON" unless data.is_a?(Hash)

        oauth = data["claudeAiOauth"]
        access = oauth.is_a?(Hash) ? oauth["accessToken"] : nil
        raise Invalid, "#{CREDENTIALS} has no credentials" unless access.is_a?(String) && !access.empty?

        data
      end
    end
  end
end
