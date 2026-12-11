require "json"

module Triage
  class CodexRunner < AgentRunner
    NAME = "codex".freeze
    CONVERSATION = "thread".freeze
    ZERO_USAGE = { input_tokens: 0, cached_input_tokens: 0, output_tokens: 0 }.freeze
    SNIPPET_CHARS = 300
    # codex thread ids are UUIDs; the id goes on the command line, so it must not look like an option
    CONVERSATION_ID = Processor::CodexHome::THREAD_ID
    SCHEMA_FILE = Processor::Unpacker::SCHEMA_FILE
    # codex itself, outside its sandbox, takes instructions, skills, project config and a git repo from its working
    # directory
    READ_BY = %w[AGENTS.md AGENTS.override.md .agents .codex .git].freeze
    PROFILE = "triage".freeze
    # without it commands can not bind or listen on any socket (no server, no pg_regress): commands get a network
    # namespace of their own with loopback and Unix sockets, the only way out is codex's proxy, which lets no host
    # through. Without features.network_proxy the same table opens the container's network.
    NETWORK = "network={enabled=true,allow_local_binding=true,allowed_domains=[]," \
              "dangerously_allow_all_unix_sockets=true}".freeze
    HOME_ENV = "CODEX_HOME".freeze

    Parsed = Struct.new(
      :conversation_id, :structured_output, :usage, :had_model_output, :error, :last_error, :completed, :failed,
      :sandbox_failed, :sandbox_output, keyword_init: true
    ) do
      # a command that failed on its own exit status still ran
      def commands = completed + failed - sandbox_failed

      def denials = 0

      def sandboxed? = completed.zero? && failed.positive? && sandbox_failed == failed
    end

    # the -c options that make the paths unreadable and unwritable for the agent's commands and refuse every
    # request to leave the sandbox; paths must be the real paths inside the container
    def self.sandbox_options(codex_home_path, proxy_dir)
      hidden = [ codex_home_path, proxy_dir ].map(&:to_s)
      hidden.each do |path|
        raise ArgumentError, "not an absolute path: #{path.inspect}" unless path.start_with?("/")
        raise ArgumentError, "control character in path: #{path.inspect}" if path.match?(/[\x00-\x1f\x7f]/)
      end
      # a TOML basic string takes JSON's escapes of quotes and backslashes; JSON leaves DEL raw, which TOML refuses
      filesystem = hidden.map { |path| "#{JSON.generate(path)}=\"none\"" }.join(",")
      [
        "-c", %(default_permissions="#{PROFILE}"),
        "-c", %(permissions={#{PROFILE}={extends=":workspace",filesystem={#{filesystem}},#{NETWORK}}}),
        "-c", "features.network_proxy=true",
        "-c", %(approval_policy="never")
      ]
    end

    def prepare_home!
      super
      @home.write_config!
      true
    end

    def command(paths, argument, conversation_id: nil)
      hidden = Processor::Turns.hidden_paths(@home.path, paths.proxy_dir)
      options = [
        "--json", "--skip-git-repo-check", "--ignore-rules", "--output-schema", File.join(paths.job_dir, SCHEMA_FILE),
        "-m", model, "-c", "model_reasoning_effort=#{JSON.generate(effort)}", *self.class.sandbox_options(*hidden),
        *([ "--cyber-access-program", @config.access_program ] if @config.access_program)
      ]
      return [ "codex", "exec", *options, argument ] unless conversation_id

      [ "codex", "exec", "resume", conversation_id, argument, *options ]
    end

    def self.parse(events_path, sandbox_pattern)
      state = {
        conversation_id: nil, answer: nil, usage: ZERO_USAGE.dup, output: false, error: nil, last_error: nil,
        completed: 0, failed: 0, sandbox_failed: 0, sandbox_output: nil
      }
      Processor::Turns.each_event(events_path) { |event| absorb(state, event, sandbox_pattern) }
      Parsed.new(
        conversation_id: state[:conversation_id], structured_output: answer_object(state[:answer]), usage: state[:usage],
        had_model_output: state[:output], error: state[:error], last_error: state[:last_error],
        completed: state[:completed], failed: state[:failed], sandbox_failed: state[:sandbox_failed],
        sandbox_output: state[:sandbox_output]
      )
    end

    def self.absorb(state, event, sandbox_pattern)
      case event["type"]
      when "thread.started"
        id = event["thread_id"]
        state[:conversation_id] ||= id if id.is_a?(String) && id.match?(CONVERSATION_ID)
      when "item.completed"
        absorb_item(state, event["item"], sandbox_pattern)
      when "turn.completed"
        usage = event["usage"]
        return unless usage.is_a?(Hash)

        state[:usage][:input_tokens] += Processor::Turns.count(usage["input_tokens"])
        state[:usage][:cached_input_tokens] += Processor::Turns.count(usage["cached_input_tokens"])
        # reasoning tokens are part of output_tokens
        state[:usage][:output_tokens] += Processor::Turns.count(usage["output_tokens"])
      when "turn.failed"
        error = event["error"]
        state[:error] = Processor::Turns.string(error["message"]) || state[:error] if error.is_a?(Hash)
      when "error"
        state[:last_error] = Processor::Turns.string(event["message"]) || state[:last_error]
      end
    end

    def self.absorb_item(state, item, sandbox_pattern)
      return unless item.is_a?(Hash)

      case item["type"]
      when "agent_message"
        state[:output] = true
        state[:answer] = Processor::Turns.string(item["text"])
      when "command_execution"
        case item["status"]
        when "completed" then state[:completed] += 1
        when "failed"
          state[:failed] += 1
          output = Processor::Turns.sanitize(Processor::Turns.string(item["aggregated_output"]))
          return unless output.match?(sandbox_pattern)

          state[:sandbox_failed] += 1
          state[:sandbox_output] ||= output.strip.first(SNIPPET_CHARS)
        end
      end
    end

    def self.answer_object(text)
      return nil unless text

      value = JSON.parse(text)
      value.is_a?(Hash) ? value : nil
    rescue JSON::ParserError
      nil
    end

    private_class_method :absorb, :absorb_item, :answer_object

    private

    def parse(events) = self.class.parse(events, @config.pattern(:sandbox))

    # the shipped config.toml too, every turn
    def clean_job_dir(paths)
      super
      @home.write_config!
    end

    def own_failure(parsed)
      return unless parsed.sandboxed?

      [ "sandbox", "all #{parsed.failed} commands of the agent failed in the sandbox: #{parsed.sandbox_output}" ]
    end

    # a turn without an answer that reports an error is judged by that error, whatever the exit status
    def unanswered(ran, parsed, stderr)
      return [ "agent", "no structured output" ] if ran.exit_code == 0 && error_texts(parsed).empty?

      [ classify(parsed, stderr), message_of(ran, parsed, stderr) ]
    end

    def classify(parsed, stderr)
      text = error_texts(parsed)
      if text.empty?
        return Processor::Turns.stderr_tail(stderr).match?(@config.pattern(:auth)) ? "auth" : "agent"
      end

      kind_of(Processor::Turns.sanitize(text.join("\n")))
    end

    def error_texts(parsed)
      [ parsed.error, parsed.last_error ].select { |t| t.is_a?(String) && !t.strip.empty? }.uniq
    end

    def error_message(parsed) = error_texts(parsed).first

    def check_text!(text, what)
      super
      # codex would take it for an option
      raise ArgumentError, "#{what} starts with a dash" if text.start_with?("-")
    end
  end
end
