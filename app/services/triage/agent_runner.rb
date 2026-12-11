module Triage
  # one turn of an agent CLI in an agent container; a variant names its CLI's command, events, conversation ids and
  # the job dir entries its CLI reads outside the sandbox
  class AgentRunner
    CONTAINER_GRACE_S = 120
    MAX_ARGUMENT_BYTES = 100_000
    MESSAGE_CHARS = 4000
    # the first that matches a failed turn's error text wins
    TEXT_KINDS = %i[refused sandbox auth usage_limit capacity].freeze
    INSTRUCTIONS = Processor::Turns::INSTRUCTIONS
    Result = Processor::Turns::Result

    def initialize(config:, box:, home:)
      @config = config
      @box = box
      @home = home
    end

    def name = self.class::NAME
    def model = @config.model
    def effort = @config.effort

    def prepare_home!
      @home.ensure_login!
      true
    end

    def abort!
      @box.abort!
    end

    def call(paths, turn:, timeout:)
      minutes = Processor::Turns.minutes(timeout)
      prompt = "#{Processor::Turns.where(paths.job_dir)} #{INSTRUCTIONS} This turn has #{minutes} minutes."
      run(paths, turn:, timeout:, argument: prompt)
    end

    def resume(paths, turn:, timeout:, conversation_id:, message:)
      raise ArgumentError, "bad conversation id" unless conversation_id?(conversation_id)
      raise ArgumentError, "message must be a non-empty string" unless message.is_a?(String) && !message.empty?

      run(paths, turn:, timeout:, argument: message, conversation_id:)
    end

    private

    def conversation_id?(id) = id.is_a?(String) && id.match?(self.class::CONVERSATION_ID)

    def run(paths, turn:, timeout:, argument:, conversation_id: nil)
      raise ArgumentError, "turn must be a positive integer" unless turn.is_a?(Integer) && turn.positive?
      raise ArgumentError, "timeout must be at least 1 second" unless timeout.is_a?(Numeric) && timeout.to_i >= 1

      check_text!(argument, conversation_id ? "message" : "prompt")
      limit = timeout.to_i + CONTAINER_GRACE_S
      clean_job_dir(paths)
      cmd = command(paths, argument, conversation_id:)
      events = paths.events(turn)
      stderr = paths.stderr(turn)
      ran = @box.run(
        cmd:, home: @home.path, name: "triage-#{paths.run_id}-#{turn}", timeout: limit, out: events, err: stderr,
        proxy_dir: paths.proxy_dir, job_dir: paths.job_dir, env_file: paths.env_file, home_env: self.class::HOME_ENV
      )
      parsed = parse(events)
      kind, message = failure(ran, parsed, stderr, limit, conversation_id)
      Result.new(
        exit_code: ran.exit_code, timed_out: ran.timed_out, aborted: ran.aborted, usage: parsed.usage, command: cmd,
        failure_kind: kind, error_message: message && message.first(MESSAGE_CHARS),
        conversation_id: conversation_id || started(parsed), structured_output: parsed.structured_output,
        had_model_output: parsed.had_model_output, duration_s: ran.duration_s, denied: parsed.denials,
        commands: parsed.commands
      )
    end

    # the CLI reads these outside its sandbox, and code run outside it (the verification) can write them
    def clean_job_dir(paths)
      self.class::READ_BY.each { |entry| Processor::Turns.remove_entry(File.join(paths.job_dir, entry)) }
      Processor::Turns.restore_schema(paths)
    end

    def started(parsed) = parsed.conversation_id

    def failure(ran, parsed, stderr, limit, resumed)
      return [ "aborted", message_of(ran, parsed, stderr) ] if ran.aborted

      own = own_failure(parsed)
      return own if own
      return [ "timeout", "#{name} did not finish within #{limit}s" ] if ran.timed_out
      # its answer would come without the conversation it was asked to continue
      if resumed && parsed.conversation_id && parsed.conversation_id != resumed
        return [ "agent", "#{name} started a new #{self.class::CONVERSATION} #{parsed.conversation_id} instead of " \
                          "resuming #{resumed}" ]
      end
      return [ nil, nil ] if ran.exit_code == 0 && parsed.structured_output

      unanswered(ran, parsed, stderr)
    end

    def kind_of(text) = TEXT_KINDS.find { |kind| text.match?(@config.pattern(kind)) }&.to_s || "agent"

    def message_of(ran, parsed, stderr)
      text = error_message(parsed) || Processor::Turns.stderr_tail(stderr)
      text = "#{name} failed (#{ran.exit_code ? "exit #{ran.exit_code}" : "no exit status"})" if text.strip.empty?
      Processor::Turns.sanitize(text)
    end

    def check_text!(text, what)
      raise ArgumentError, "#{what} must be a string" unless text.is_a?(String)
      raise ArgumentError, "#{what} contains a NUL byte" if text.include?("\0")
      raise ArgumentError, "#{what} is longer than #{MAX_ARGUMENT_BYTES} bytes" if text.bytesize > MAX_ARGUMENT_BYTES
    end
  end
end
