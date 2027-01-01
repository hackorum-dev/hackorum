require "fileutils"

module Lineage
  # one codex run over a prepared job dir, in a container; everything it reports comes from the container's output
  class CodexRunner
    ZERO_USAGE = { input_tokens: 0, cached_input_tokens: 0, output_tokens: 0 }.freeze
    Result = Struct.new(:exit_code, :timed_out, :aborted, :usage, :command, :failure_kind, :error_message, keyword_init: true) do
      def self.aborted(command)
        new(exit_code: nil, timed_out: false, aborted: true, usage: ZERO_USAGE.dup, command: command,
            failure_kind: "aborted", error_message: nil)
      end
    end
    STDERR_LINES = 20
    SCHEMA_FILE = JobBundle::SCHEMA_FILE

    FAILURE_PATTERNS = {
      "usage_limit" => /usage limit|quota|insufficient|billing/i,
      "capacity" => /capacity|rate limit|overloaded|not available|unavailable|try again later/i
    }.freeze

    attr_reader :model, :effort

    def initialize(kind:, box:, home:, model:, effort:, timeout:, mirror: nil)
      @kind = kind
      @box = box
      @home = home
      @model = model
      @effort = effort
      @timeout = timeout
      @mirror = mirror
    end

    def call(paths, attempt: 1)
      FileUtils.rm_f(paths.result)
      @home.write_config!
      add_schema(paths.job_dir)
      cmd = command(paths)
      ran = @box.analyse(
        cmd:, home: @home.path, home_env: Triage::CodexRunner::HOME_ENV, timeout: @timeout, mirror: @mirror,
        name: "triage-#{@kind.name}-#{paths.topic_id}-#{paths.run_id}-#{attempt}",
        out: paths.events(attempt), err: paths.stderr(attempt), proxy_dir: paths.proxy_dir, job_dir: paths.job_dir,
        # too long for the command line, and saves the model a call to read it
        stdin: File.join(paths.job_dir, @kind.stdin_file)
      )
      seen = read_events(paths.events(attempt))
      File.write(paths.result, seen[:answer]) if seen[:answer]
      Result.new(exit_code: ran.exit_code, timed_out: ran.timed_out, aborted: ran.aborted, usage: seen[:usage],
                 command: cmd, failure_kind: failure_kind(ran, seen[:error]), error_message: seen[:error])
    end

    # safe from a trap handler; sticky, later calls do not start a container
    def abort!
      @box.abort!
    end

    def self.stderr_tail(path)
      Triage::Processor::Turns.stderr_tail(path).lines.last(STDERR_LINES).join
    end

    def self.classify(message)
      return nil if message.blank?
      FAILURE_PATTERNS.each { |kind, re| return kind if message.match?(re) }
      nil
    end

    private

    def command(paths)
      hidden = Triage::Processor::Turns.hidden_paths(@home.path, paths.proxy_dir)
      [ "codex", "exec", "--json", "--ephemeral", "--skip-git-repo-check", "--ignore-rules",
        "--output-schema", File.join(paths.job_dir, SCHEMA_FILE),
        "-m", @model, "-c", "model_reasoning_effort=#{JSON.generate(@effort)}",
        *Triage::CodexRunner.sandbox_options(*hidden), @kind.prompt ]
    end

    # the bundle's copy matches the prompt it was rendered with
    def add_schema(job_dir)
      target = File.join(job_dir, SCHEMA_FILE)
      FileUtils.cp(@kind.schema, target) unless File.exist?(target)
    end

    def failure_kind(ran, error)
      return "aborted" if ran.aborted
      return "timeout" if ran.timed_out
      return nil if ran.exit_code == 0
      self.class.classify(error) || "codex"
    end

    # answer: the last message of the agent, as text
    def read_events(path)
      seen = { usage: ZERO_USAGE.dup, answer: nil, error: nil }
      Triage::Processor::Turns.each_event(path) do |event|
        case event["type"]
        when "item.completed"
          item = event["item"]
          seen[:answer] = item["text"] if item.is_a?(Hash) && item["type"] == "agent_message" && item["text"].is_a?(String)
        when "turn.completed"
          usage = event["usage"]
          seen[:usage].each_key { |k| seen[:usage][k] += usage[k.to_s].to_i } if usage.is_a?(Hash)
        when "error" then seen[:error] = event["message"].presence || seen[:error]
        when "turn.failed" then seen[:error] = event.dig("error", "message").presence || seen[:error]
        end
      end
      seen
    end
  end
end
