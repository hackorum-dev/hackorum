require "fileutils"
require "json"

module Triage
  module Processor
    class ClaudeHome < LoginHome
      NoLogin = Class.new(Processor::NoLogin)

      RUNNER = "claude".freeze
      DIR = "claude-home".freeze
      CREDENTIALS = ".credentials.json".freeze
      LOGIN_FILE = CREDENTIALS
      SECRET_KEYS = %w[accessToken refreshToken].freeze
      CLI_ENV = %w[
        DISABLE_AUTOUPDATER=1 DISABLE_TELEMETRY=1 DISABLE_ERROR_REPORTING=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
        ENABLE_CLAUDEAI_MCP_SERVERS=false CLAUDE_CODE_DISABLE_BUNDLED_SKILLS=1 CLAUDE_CODE_DISABLE_AUTO_MEMORY=1
      ].freeze
      LIMITS_FILE = "claude-limits.json".freeze
      MAX_LIMITS_SIZE = 65_536
      SESSION_ID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

      def limits_file = File.join(root, "ctl", LIMITS_FILE)

      # merges the turn's rate_limit_info hashes into the limits file; false when it cannot be written
      def record_limits(infos)
        updates = limit_updates(infos)
        return true if updates.empty?

        HostFile.locked(limits_file) { write_limits(limits.merge(updates)) }
        true
      rescue SystemCallError, JSON::JSONError
        false
      end

      def limits
        data = HostFile.read(limits_file, cap: MAX_LIMITS_SIZE, json: true)
        data.is_a?(Hash) ? data.select { |type, entry| type.is_a?(String) && entry.is_a?(Hash) } : {}
      rescue HostFile::Error
        {}
      end

      def login_argv = [ "env", *CLI_ENV, "claude", "auth", "login" ]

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

            before = removed.size
            [ "#{id}.jsonl", id ].each do |entry|
              target = File.join(project, entry)
              next unless File.exist?(target) || File.symlink?(target)

              Turns.remove_entry(target)
              removed << target
            end
            remove_if_empty(project) if removed.size > before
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
        FileUtils.mkdir_p(File.dirname(limits_file))
        HostFile.write(limits_file, JSON.generate(data))
      end

      def remove_if_empty(dir)
        Dir.rmdir(dir) if Dir.empty?(dir)
      rescue Errno::ENOTEMPTY, Errno::ENOENT
        nil
      end

      def secret_values(data)
        oauth = data["claudeAiOauth"]
        oauth.is_a?(Hash) ? SECRET_KEYS.map { |key| oauth[key] } : []
      end

      def credentials?(data)
        oauth = data["claudeAiOauth"]
        filled?(oauth.is_a?(Hash) ? oauth["accessToken"] : nil)
      end
    end
  end
end
