require "fileutils"
require "json"

module Lineage
  class CodexRunner
    ZERO_USAGE = { input_tokens: 0, cached_input_tokens: 0, output_tokens: 0 }.freeze
    Result = Struct.new(:exit_code, :timed_out, :aborted, :usage, :command, :failure_kind, :error_message, keyword_init: true) do
      def self.aborted(command)
        new(exit_code: nil, timed_out: false, aborted: true, usage: ZERO_USAGE.dup, command: command,
            failure_kind: "aborted", error_message: nil)
      end
    end
    STDERR_TAIL_BYTES = 4000

    FAILURE_PATTERNS = {
      "usage_limit" => /usage limit|quota|insufficient|billing/i,
      "capacity" => /capacity|rate limit|overloaded|not available|unavailable|try again later/i
    }.freeze

    CONFIG_SOURCE = Rails.root.join("config/lineage/codex.config.toml")
    SCHEMA_PATH = Rails.root.join("config/lineage/result.schema.json")
    # README.md comes on stdin: saves the model a call to read it
    PROMPT = "Your instructions are the README.md of the working directory, given below. " \
             "Your final message must be only the JSON object the output schema describes."
    KILL_GRACE = 10

    def initialize(repo_path: nil, model: nil, effort: nil, timeout: 1200,
                   config_source: CONFIG_SOURCE, schema_path: nil, prompt: PROMPT,
                   sandbox: "workspace-write", stdin_file: "README.md",
                   codex_bin: ENV.fetch("CODEX_BIN", "codex"),
                   codex_home: Rails.root.join("tmp/codex_home").to_s,
                   auth_path: File.expand_path("~/.codex/auth.json"), poll: 1)
      @repo_path = repo_path.to_s
      @model = model
      @effort = effort
      @timeout = timeout
      @config_source = config_source.to_s
      @schema_path = schema_path&.to_s
      @prompt = prompt
      @sandbox = sandbox
      @stdin_file = stdin_file
      @codex_bin = codex_bin
      @codex_home = codex_home.to_s
      @auth_path = auth_path
      @poll = poll
      @aborted = false
    end

    def call(job_dir)
      cmd = command(job_dir)
      return Result.aborted(cmd) if @aborted
      prepare_home!
      pid = Process.spawn({ "CODEX_HOME" => @codex_home }, *cmd,
                          pgroup: true,
                          in: stdin_path(job_dir) || File::NULL,
                          out: File.join(job_dir, "events.jsonl"),
                          err: File.join(job_dir, "stderr.txt"))
      status, timed_out = wait(pid)
      exit_code = status&.exitstatus || (status&.termsig && 128 + status.termsig)
      events = File.join(job_dir, "events.jsonl")
      message = error_message(events)
      Result.new(exit_code: exit_code, timed_out: timed_out, aborted: @aborted, usage: usage(events), command: cmd,
                 failure_kind: failure_kind(exit_code, timed_out, message), error_message: message)
    end

    # what runs, also when the profile config picks it
    def model = @model || config_setting("model")
    def effort = @effort || config_setting("model_reasoning_effort")

    # safe from a trap handler: just a flag, wait sends the signals; sticky, later calls do not spawn
    def abort!
      @aborted = true
    end

    def self.stderr_tail(job_dir)
      path = File.join(job_dir, "stderr.txt")
      return "" unless File.exist?(path)
      text = File.read(path)
      text.byteslice([ text.bytesize - STDERR_TAIL_BYTES, 0 ].max..).scrub.lines.last(20).join
    end

    def self.classify(message)
      return nil if message.blank?
      FAILURE_PATTERNS.each { |kind, re| return kind if message.match?(re) }
      nil
    end

    def command(job_dir)
      cmd = [ @codex_bin, "exec", "--skip-git-repo-check", "-C", job_dir,
              "-s", @sandbox, "--output-schema", schema_path(job_dir),
              "--json", "-o", File.join(job_dir, "result.json") ]
      cmd += [ "-m", @model ] if @model
      cmd += [ "-c", "model_reasoning_effort=\"#{@effort}\"" ] if @effort
      cmd << @prompt
    end

    def stdin_path(job_dir)
      path = @stdin_file && File.join(job_dir, @stdin_file)
      path if path && File.exist?(path)
    end

    # the bundle's copy matches the prompt it was rendered with
    def schema_path(job_dir)
      return @schema_path if @schema_path
      bundled = File.join(job_dir, JobBundle::SCHEMA_FILE)
      File.exist?(bundled) ? bundled : SCHEMA_PATH.to_s
    end

    def prepare_home!
      FileUtils.mkdir_p(@codex_home)
      config = File.join(@codex_home, "config.toml")
      FileUtils.cp(@config_source, config) unless File.exist?(config) && File.read(config) == File.read(@config_source)
      auth = File.join(@codex_home, "auth.json")
      return if File.exist?(auth)
      File.delete(auth) if File.symlink?(auth)
      raise "codex auth file missing: #{@auth_path}" unless File.exist?(@auth_path)
      File.symlink(File.expand_path(@auth_path), auth)
    end

    private

    # a top-level key of the profile, before any [section]
    def config_setting(key)
      return unless File.exist?(@config_source)

      File.read(@config_source).split(/^\[/).first[/^#{key}\s*=\s*"([^"]+)"/, 1]
    end

    def wait(pid)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout
      term_at = nil
      timed_out = false
      killed = false
      loop do
        _, status = Process.wait2(pid, Process::WNOHANG)
        return [ status, timed_out ] if status
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if term_at.nil? && (@aborted || now > deadline)
          timed_out = true unless @aborted
          term_at = now
          kill_group("TERM", pid)
        elsif term_at && !killed && now > term_at + KILL_GRACE
          kill_group("KILL", pid)
          killed = true
        end
        sleep @poll
      end
    end

    def kill_group(sig, pid)
      Process.kill(sig, -pid)
    rescue Errno::ESRCH
      nil
    end

    def failure_kind(exit_code, timed_out, message)
      return "aborted" if @aborted
      return "timeout" if timed_out
      return nil if exit_code == 0
      self.class.classify(message) || "codex"
    end

    def events(path)
      return unless File.exist?(path)
      File.foreach(path) do |line|
        event = JSON.parse(line) rescue next
        yield event if event.is_a?(Hash)
      end
    end

    def usage(events_path)
      totals = ZERO_USAGE.dup
      events(events_path) do |event|
        next unless event["type"] == "turn.completed" && event["usage"].is_a?(Hash)
        totals.each_key { |k| totals[k] += event["usage"][k.to_s].to_i }
      end
      totals
    end

    def error_message(events_path)
      message = nil
      events(events_path) do |event|
        text = case event["type"]
        when "error" then event["message"]
        when "turn.failed" then event.dig("error", "message")
        end
        message = text if text.present?
      end
      message
    end
  end
end
