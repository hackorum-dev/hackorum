require "json"

module Triage
  class AgyRunner
    ZERO_USAGE = { input_tokens: 0, cached_input_tokens: 0, output_tokens: 0 }.freeze
    INSTRUCTIONS = "Your instructions are the file README.md in it: read it first and follow it. Commands do not " \
                   "start in it: begin every command with `cd \"$PGT_JOB\"` (that directory) or give it as the " \
                   "command's working directory, and give file tools absolute paths under it. Your final answer is " \
                   "the result object the schema describes.".freeze
    COMMAND_TOOL = "run_command".freeze
    STDERR_TAIL_BYTES = 4000
    MESSAGE_CHARS = 4000
    REFUSAL_CHARS = 300
    MAX_LINE_BYTES = 5 * 1024 * 1024
    MAX_STDERR_SCAN = 1024 * 1024
    CONVERSATION_ID = /\A[A-Za-z0-9-]{8,64}\z/
    AGY_ERROR_PREFIX = "AGY_ERROR: ".freeze
    SCHEMA_FILE = "result.schema.json".freeze
    CONTAINER_GRACE_S = 120
    MAX_ARGUMENT_BYTES = 100_000
    # the trees under the root the agent's sandboxed commands may see, and where pgt lives in the image
    TREES = %w[src inst build repo.git].freeze
    IMAGE_DIR = "/opt/triage".freeze

    Result = Struct.new(
      :exit_code, :timed_out, :aborted, :usage, :command, :failure_kind, :error_message,
      :conversation_id, :structured_output, :had_model_output, :duration_s, :denied, :commands, keyword_init: true
    )
    Parsed = Struct.new(
      :conversation_id, :status, :error, :finished_reason, :structured_output, :usage, :had_model_output, :agy_error,
      :denied, :commands, :refusal, keyword_init: true
    )

    def initialize(config:, agy_box:, agy_home:, settings: Triage::Processor::AgyHome::SETTINGS_PATH)
      @config = config
      @agy_box = agy_box
      @agy_home = agy_home
      @settings = JSON.generate(JSON.parse(File.read(settings)))
    end

    def model = @config.model
    def effort = @config.effort

    def prepare_home!
      @agy_home.ensure_login!
    end

    def abort!
      @agy_box.abort!
    end

    # the --add-dir trees can pass for the working directory, so every message names it
    def self.where(job_dir) = "Your working directory is #{job_dir}."

    def call(paths, turn:, timeout:)
      prompt = "#{self.class.where(paths.job_dir)} #{INSTRUCTIONS} This turn has #{self.class.minutes(timeout)} minutes."
      check_text!(prompt, "prompt")
      run(paths, turn:, timeout:, argument: prompt)
    end

    def resume(paths, turn:, timeout:, conversation_id:, message:)
      unless conversation_id.is_a?(String) && conversation_id.match?(CONVERSATION_ID)
        raise ArgumentError, "bad conversation id"
      end
      raise ArgumentError, "message must be a non-empty string" unless message.is_a?(String) && !message.empty?

      check_text!(message, "message")

      run(paths, turn:, timeout:, argument: message, conversation_id:)
    end

    # agy in its sandbox: commands see the job dir, /tmp and the trees, not the login or a network. In auto mode a
    # reviewer model lets commands out of the sandbox; accept-edits with proceed-in-sandbox refuses that headless.
    def command(job_dir, argument, seconds, conversation_id: nil)
      permissions = if @config.skip_permissions
        [ "--dangerously-skip-permissions" ]
      else
        [ "--mode", "accept-edits", "--settings", @settings ]
      end
      dirs = TREES.map { |dir| File.join(@agy_box.root.to_s, dir) } + [ IMAGE_DIR ]
      cmd = [
        "agy", "-p", argument, "--model", model, "--output-format", "stream-json",
        "--json-schema", File.join(job_dir, SCHEMA_FILE), *permissions, "--print-timeout", "#{seconds}s",
        *dirs.flat_map { |dir| [ "--add-dir", dir ] }
      ]
      cmd += [ "--conversation", conversation_id ] if conversation_id
      cmd
    end

    def self.minutes(seconds) = [ seconds.to_i / 60, 1 ].max

    def self.stderr_tail(path)
      sanitize(read_tail(path, STDERR_TAIL_BYTES))
    end

    def self.stderr_text(path) = sanitize(read_tail(path, MAX_STDERR_SCAN))

    def self.parse(events_path, stderr_path)
      state = { conversation_id: nil, result: nil, steps: ZERO_USAGE.dup, output: false, commands: 0, refusal: nil }
      each_event(events_path) { |event| absorb(state, event) }
      result = state[:result] || {}
      usage = result["usage"].is_a?(Hash) ? usage_from(result["usage"]) : state[:steps]
      output = result["structured_output"]
      denied = result["denied_actions"]
      Parsed.new(
        conversation_id: state[:conversation_id] || conversation_id(result["conversation_id"]),
        status: string(result["status"]), error: string(result["error"]),
        finished_reason: string(result["finished_reason"]),
        structured_output: output.is_a?(Hash) ? output : nil,
        usage:, had_model_output: state[:output], agy_error: agy_error(stderr_path),
        denied: denied.is_a?(Array) ? denied.size : 0, commands: state[:commands], refusal: state[:refusal]
      )
    end

    def self.sanitize(text)
      text.to_s.dup.force_encoding(Encoding::UTF_8).scrub.delete("\0")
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

    def self.absorb(state, event)
      case event["event"]
      when "init"
        state[:conversation_id] ||= conversation_id(event["conversation_id"])
      when "result"
        state[:result] = event["result"] if event["result"].is_a?(Hash)
      when "step_update"
        step = event["step_update"]
        return unless step.is_a?(Hash)

        state[:commands] += 1 if command_done?(step)
        state[:refusal] ||= refusal_of(step)
        return unless step["usage"].is_a?(Hash)

        usage = usage_from(step["usage"])
        usage.each { |k, v| state[:steps][k] += v }
        state[:output] = true if step["step_type"] == "agent_response" && step["usage"]["output_tokens"].is_a?(Integer) &&
                                 step["usage"]["output_tokens"] > 0
      end
    end

    # agy's reason for the first tool call it refused
    def self.refusal_of(step)
      info = step["tool_info"]
      return nil unless step["step_type"] == "tool" && step["state"] == "ERROR" && info.is_a?(Hash)

      error = info["error"]
      text = error.is_a?(Hash) ? error["message"] : nil
      text.is_a?(String) && text.include?("permission") ? sanitize(text).first(REFUSAL_CHARS) : nil
    end

    # a refused command can also end DONE, but without output
    def self.command_done?(step)
      info = step["tool_info"]
      step["step_type"] == "tool" && step["tool_name"] == COMMAND_TOOL && step["state"] == "DONE" && info.is_a?(Hash) &&
        info["output"].is_a?(String) && !info["output"].empty?
    end

    def self.usage_from(raw)
      {
        input_tokens: count(raw["input_tokens"]),
        cached_input_tokens: count(raw["cache_read_tokens"]),
        output_tokens: count(raw["output_tokens"]) + count(raw["thinking_tokens"])
      }
    end

    def self.count(value)
      value.is_a?(Integer) && value > 0 ? value : 0
    end

    def self.string(value)
      value.is_a?(String) ? value : nil
    end

    def self.conversation_id(value)
      value.is_a?(String) && value.match?(CONVERSATION_ID) ? value : nil
    end

    def self.agy_error(path)
      text = stderr_text(path)
      line = text.lines.reverse_each.find { |l| l.start_with?(AGY_ERROR_PREFIX) }
      return unless line

      data = JSON.parse(line.delete_prefix(AGY_ERROR_PREFIX))
      data.is_a?(Hash) ? data : nil
    rescue StandardError
      nil
    end

    private_class_method :read_tail, :decode, :absorb, :usage_from, :count,
                         :string, :conversation_id, :agy_error

    private

    def run(paths, turn:, timeout:, argument:, conversation_id: nil)
      raise ArgumentError, "turn must be a positive integer" unless turn.is_a?(Integer) && turn.positive?
      raise ArgumentError, "timeout must be at least 1 second" unless timeout.is_a?(Numeric) && timeout.to_i >= 1

      seconds = timeout.to_i
      cmd = command(paths.job_dir, argument, seconds, conversation_id:)
      events = paths.events(turn)
      stderr = paths.stderr(turn)
      ran = @agy_box.run(
        mode: :agent, cmd:, home: paths.home, name: "triage-#{paths.run_id}-#{turn}",
        timeout: seconds + CONTAINER_GRACE_S, out: events, err: stderr,
        proxy_dir: paths.proxy_dir, job_dir: paths.job_dir, env_file: paths.env_file
      )
      parsed = self.class.parse(events, stderr)
      kind, message = failure(ran, parsed, stderr)
      Result.new(
        exit_code: ran.exit_code, timed_out: ran.timed_out, aborted: ran.aborted, usage: parsed.usage, command: cmd,
        failure_kind: kind, error_message: message && message.first(MESSAGE_CHARS),
        conversation_id: parsed.conversation_id, structured_output: parsed.structured_output,
        had_model_output: parsed.had_model_output, duration_s: ran.duration_s, denied: parsed.denied,
        commands: parsed.commands
      )
    end

    def failure(ran, parsed, stderr)
      return [ "aborted", message_of(ran, parsed, stderr) ] if ran.aborted

      if parsed.denied.positive? && parsed.commands.zero?
        return [ "sandbox", "agy denied #{parsed.denied} actions and ran no command of the agent" ]
      end

      agy_error = parsed.agy_error
      if ran.timed_out || parsed.finished_reason == "print_timeout" || agy_error&.dig("reason") == "print_timeout"
        return [ "timeout", message_of(ran, parsed, stderr) ]
      end

      success = parsed.status == "SUCCESS"
      return [ nil, nil ] if ran.exit_code == 0 && success && parsed.structured_output

      # headless agy ends the turn at the first action it refuses, without an answer
      if ran.exit_code == 0 && success && parsed.denied.positive?
        return [ "denied", parsed.refusal || "agy refused #{parsed.denied} actions" ]
      end
      return [ "agent", "no structured output" ] if ran.exit_code == 0 && success

      [ classify(parsed, agy_error, stderr), message_of(ran, parsed, stderr) ]
    end

    def classify(parsed, agy_error, stderr)
      status = agy_error&.dig("status")
      return "auth" if status == "UNAUTHENTICATED"
      return "usage_limit" if status == "RESOURCE_EXHAUSTED"

      text = match_text(parsed)
      if text.nil?
        return "auth" if self.class.stderr_tail(stderr).match?(@config.pattern(:auth))

        return "agent"
      end
      if text.match?(@config.pattern(:sandbox)) then "sandbox"
      elsif text.match?(@config.pattern(:auth)) then "auth"
      elsif text.match?(@config.pattern(:usage_limit)) then "usage_limit"
      elsif text.match?(@config.pattern(:capacity)) then "capacity"
      else "agent"
      end
    end

    def match_text(parsed)
      parts = [ parsed.error, parsed.agy_error&.dig("short_error") ].select { |t| t.is_a?(String) && !t.strip.empty? }
      parts.empty? ? nil : self.class.sanitize(parts.join("\n"))
    end

    def check_text!(text, what)
      raise ArgumentError, "#{what} must be a string" unless text.is_a?(String)
      raise ArgumentError, "#{what} contains a NUL byte" if text.include?("\0")
      raise ArgumentError, "#{what} is longer than #{MAX_ARGUMENT_BYTES} bytes" if text.bytesize > MAX_ARGUMENT_BYTES
    end

    def message_of(ran, parsed, stderr)
      candidates = [ parsed.error, parsed.agy_error&.dig("short_error") ]
      text = candidates.find { |c| c.is_a?(String) && !c.strip.empty? }
      text = self.class.stderr_tail(stderr) if text.nil? || text.strip.empty?
      text = "agy failed (#{ran.exit_code ? "exit #{ran.exit_code}" : "no exit status"})" if text.strip.empty?
      self.class.sanitize(text)
    end
  end
end
