require "fileutils"
require "json"

module Triage
  class CodexRunner
    ZERO_USAGE = { input_tokens: 0, cached_input_tokens: 0, output_tokens: 0 }.freeze
    INSTRUCTIONS = "Your instructions are the file README.md in it: read it first and follow it. Your final answer is " \
                   "the result object the schema describes.".freeze
    MESSAGE_CHARS = 4000
    SNIPPET_CHARS = 300
    # codex thread ids are UUIDs; the id goes on the command line, so it must not look like an option
    THREAD_ID = Processor::CodexHome::THREAD_ID
    SCHEMA_FILE = Processor::Unpacker::SCHEMA_FILE
    # codex itself, outside its sandbox, takes instructions, skills, project config and a git repo from its working
    # directory; code run outside the sandbox (the verification) can write all of them
    READ_BY_CODEX = %w[AGENTS.md AGENTS.override.md .agents .codex .git].freeze
    PROFILE = "triage".freeze
    # without it commands can not bind or listen on any socket (no server, no pg_regress): commands get a network
    # namespace of their own with loopback and Unix sockets, the only way out is codex's proxy, which lets no host
    # through. Without features.network_proxy the same table opens the container's network.
    NETWORK = "network={enabled=true,allow_local_binding=true,allowed_domains=[]," \
              "dangerously_allow_all_unix_sockets=true}".freeze
    HOME_ENV = "CODEX_HOME".freeze
    CONTAINER_GRACE_S = 120
    MAX_ARGUMENT_BYTES = 100_000
    # the first that matches a failed turn's error text wins
    TEXT_KINDS = %i[refused sandbox auth usage_limit capacity].freeze

    Result = Processor::Turns::Result
    Parsed = Struct.new(
      :conversation_id, :structured_output, :usage, :had_model_output, :error, :last_error, :completed, :failed,
      :sandbox_failed, :sandbox_output, keyword_init: true
    ) do
      # a command that failed on its own exit status still ran
      def commands = completed + failed - sandbox_failed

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

    # -> the real paths of both, the proxy dir created; the box mounts them at the given paths and bwrap takes only
    # real ones: a link in a path would leave it visible
    def self.hidden_paths(codex_home_path, proxy_dir)
      FileUtils.mkdir_p(proxy_dir)
      [ codex_home_path, proxy_dir ].map(&:to_s).map do |path|
        real = File.realpath(path)
        raise ArgumentError, "#{path} is not a real path" unless real == path
        real
      end
    end

    def initialize(config:, agy_box:, codex_home:)
      @config = config
      @agy_box = agy_box
      @codex_home = codex_home
    end

    def name = "codex"
    def model = @config.model
    def effort = @config.effort

    def cumulative_usage? = false
    # a refused escalation is answered and the turn goes on
    def refusal_ends_turn? = false

    def prepare_home!
      @codex_home.ensure_login!
      @codex_home.write_config!
      true
    end

    def abort!
      @agy_box.abort!
    end

    def call(paths, turn:, timeout:)
      minutes = Processor::Turns.minutes(timeout)
      prompt = "#{Processor::Turns.where(paths.job_dir)} #{INSTRUCTIONS} This turn has #{minutes} minutes."
      run(paths, turn:, timeout:, argument: prompt)
    end

    def resume(paths, turn:, timeout:, conversation_id:, message:)
      raise ArgumentError, "bad conversation id" unless conversation_id.is_a?(String) && conversation_id.match?(THREAD_ID)
      raise ArgumentError, "message must be a non-empty string" unless message.is_a?(String) && !message.empty?

      run(paths, turn:, timeout:, argument: message, conversation_id:)
    end

    def command(paths, argument, conversation_id: nil)
      options = [
        "--json", "--skip-git-repo-check", "--ignore-rules", "--output-schema", File.join(paths.job_dir, SCHEMA_FILE),
        "-m", model, "-c", "model_reasoning_effort=#{JSON.generate(effort)}",
        *self.class.sandbox_options(*self.class.hidden_paths(@codex_home.path, paths.proxy_dir)),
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
      AgyRunner.each_event(events_path) { |event| absorb(state, event, sandbox_pattern) }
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
        state[:conversation_id] ||= id if id.is_a?(String) && id.match?(THREAD_ID)
      when "item.completed"
        absorb_item(state, event["item"], sandbox_pattern)
      when "turn.completed"
        usage = event["usage"]
        return unless usage.is_a?(Hash)

        state[:usage][:input_tokens] += count(usage["input_tokens"])
        state[:usage][:cached_input_tokens] += count(usage["cached_input_tokens"])
        # reasoning tokens are part of output_tokens
        state[:usage][:output_tokens] += count(usage["output_tokens"])
      when "turn.failed"
        error = event["error"]
        state[:error] = string(error["message"]) || state[:error] if error.is_a?(Hash)
      when "error"
        state[:last_error] = string(event["message"]) || state[:last_error]
      end
    end

    def self.absorb_item(state, item, sandbox_pattern)
      return unless item.is_a?(Hash)

      case item["type"]
      when "agent_message"
        state[:output] = true
        state[:answer] = string(item["text"])
      when "command_execution"
        case item["status"]
        when "completed" then state[:completed] += 1
        when "failed"
          state[:failed] += 1
          output = Processor::Turns.sanitize(string(item["aggregated_output"]))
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

    def self.count(value)
      value.is_a?(Integer) && value > 0 ? value : 0
    end

    def self.string(value)
      value.is_a?(String) ? value : nil
    end

    private_class_method :absorb, :absorb_item, :answer_object, :count, :string

    private

    def run(paths, turn:, timeout:, argument:, conversation_id: nil)
      raise ArgumentError, "turn must be a positive integer" unless turn.is_a?(Integer) && turn.positive?
      raise ArgumentError, "timeout must be at least 1 second" unless timeout.is_a?(Numeric) && timeout.to_i >= 1

      check_text!(argument, conversation_id ? "message" : "prompt")
      seconds = timeout.to_i
      limit = seconds + CONTAINER_GRACE_S
      clean_job_dir(paths)
      @codex_home.write_config!
      cmd = command(paths, argument, conversation_id:)
      events = paths.events(turn)
      stderr = paths.stderr(turn)
      ran = @agy_box.run(
        mode: :agent, cmd:, home: @codex_home.path, name: "triage-#{paths.run_id}-#{turn}", timeout: limit,
        out: events, err: stderr, proxy_dir: paths.proxy_dir, job_dir: paths.job_dir, env_file: paths.env_file,
        home_env: HOME_ENV, workdir: paths.job_dir
      )
      parsed = self.class.parse(events, @config.pattern(:sandbox))
      kind, message = failure(ran, parsed, stderr, limit, conversation_id)
      Result.new(
        exit_code: ran.exit_code, timed_out: ran.timed_out, aborted: ran.aborted, usage: parsed.usage, command: cmd,
        failure_kind: kind, error_message: message && message.first(MESSAGE_CHARS),
        conversation_id: conversation_id || parsed.conversation_id, structured_output: parsed.structured_output,
        had_model_output: parsed.had_model_output, duration_s: ran.duration_s, denied: 0, commands: parsed.commands
      )
    end

    def clean_job_dir(paths)
      READ_BY_CODEX.each { |name| Processor::Turns.remove_entry(File.join(paths.job_dir, name)) }
      Processor::Turns.restore_schema(paths)
    end

    def failure(ran, parsed, stderr, limit, resumed)
      return [ "aborted", message_of(ran, parsed, stderr) ] if ran.aborted
      if parsed.sandboxed?
        return [ "sandbox", "all #{parsed.failed} commands of the agent failed in the sandbox: #{parsed.sandbox_output}" ]
      end
      return [ "timeout", "codex did not finish within #{limit}s" ] if ran.timed_out
      # its answer would come without the conversation it was asked to continue
      if resumed && parsed.conversation_id && parsed.conversation_id != resumed
        return [ "agent", "codex started a new thread #{parsed.conversation_id} instead of resuming #{resumed}" ]
      end
      return [ nil, nil ] if ran.exit_code == 0 && parsed.structured_output
      # a turn without an answer that reports an error is judged by that error, whatever the exit status
      return [ "agent", "no structured output" ] if ran.exit_code == 0 && error_texts(parsed).empty?

      [ classify(parsed, stderr), message_of(ran, parsed, stderr) ]
    end

    def classify(parsed, stderr)
      text = error_texts(parsed)
      if text.empty?
        return Processor::Turns.stderr_tail(stderr).match?(@config.pattern(:auth)) ? "auth" : "agent"
      end

      text = Processor::Turns.sanitize(text.join("\n"))
      TEXT_KINDS.find { |kind| text.match?(@config.pattern(kind)) }&.to_s || "agent"
    end

    def error_texts(parsed)
      [ parsed.error, parsed.last_error ].select { |t| t.is_a?(String) && !t.strip.empty? }.uniq
    end

    def message_of(ran, parsed, stderr)
      text = error_texts(parsed).first || Processor::Turns.stderr_tail(stderr)
      text = "codex failed (#{ran.exit_code ? "exit #{ran.exit_code}" : "no exit status"})" if text.strip.empty?
      Processor::Turns.sanitize(text)
    end

    def check_text!(text, what)
      raise ArgumentError, "#{what} must be a string" unless text.is_a?(String)
      raise ArgumentError, "#{what} contains a NUL byte" if text.include?("\0")
      raise ArgumentError, "#{what} is longer than #{MAX_ARGUMENT_BYTES} bytes" if text.bytesize > MAX_ARGUMENT_BYTES
      # codex would take it for an option
      raise ArgumentError, "#{what} starts with a dash" if text.start_with?("-")
    end
  end
end
