require "rails_helper"
require "open3"
require "tmpdir"

RSpec.describe "script/triage_box.rb" do
  let(:script) { Rails.root.join("script/triage_box.rb").to_s }
  let(:root) { File.realpath(Dir.mktmpdir("box")) }
  let(:home) { File.join(root, "codex-home") }

  after { FileUtils.rm_rf(root) }

  # an engine that is not there by default: nothing here may start a container
  def run(*args, runner: nil, engine: File.join(root, "no-engine"))
    env = { "TRIAGE_ROOT" => root, "ENGINE" => engine, "TRIAGE_RUNNER" => runner, "TRIAGE_IMAGE" => "triage-test" }
    Open3.capture3(env, RbConfig.ruby, script, *args)
  end

  # an engine that only writes down its arguments
  def recording_engine
    dir = File.join(root, "engine")
    FileUtils.mkdir_p(dir)
    FileUtils.rm_f(File.join(dir, "argv"))
    path = File.join(dir, "engine")
    File.write(path, "#!/bin/sh\nprintf '%s\\0' \"$@\" > \"$(dirname \"$0\")/argv\"\n")
    File.chmod(0o755, path)
    path
  end

  def engine_argv = File.read(File.join(root, "engine", "argv")).split("\0")

  def values_of(argv, flag) = argv.each_cons(2).select { |f, _| f == flag }.map(&:last)

  def login
    FileUtils.mkdir_p(home, mode: 0o700)
    File.write(File.join(home, "auth.json"), JSON.generate(tokens: { access_token: "a" * 30 }))
  end

  def session(limits)
    dir = File.join(home, "sessions", "2026", "12", "01")
    FileUtils.mkdir_p(dir)
    line = { type: "event_msg", payload: { type: "token_count", info: nil, rate_limits: limits } }
    File.write(File.join(dir, "rollout-2026-12-01T10-00-00-01a2337a-0efd-7600-80a3-47a2480f2c16.jsonl"),
               "#{JSON.generate(line)}\n")
  end

  def at(seconds) = Time.at(seconds).utc.iso8601

  describe "quota with the codex runner" do
    it "asks for a login first" do
      out, err, status = run("quota")
      expect(status.exitstatus).to eq(1)
      expect(err).to include("triage_box: codex login auth.json is missing, run: task triage-login")
      expect(out).to be_empty
    end

    it "says go before the first codex session" do
      login
      out, err, status = run("quota")
      expect(status.exitstatus).to eq(0), err
      expect(out).to eq("no codex session yet: go\n")
    end

    it "prints each bucket with its window and what the processor would do" do
      login
      reset = Time.now.to_i + 3600
      session(primary: { used_percent: 87.5, window_minutes: 300, resets_at: reset },
              secondary: { used_percent: 50, window_minutes: 10_080, resets_at: reset + 86_400 }, plan_type: "pro")
      out, err, status = run("quota")
      expect(status.exitstatus).to eq(0), err
      expect(out.lines.map(&:chomp)).to eq([
        "primary, 300 min window: 12% left, resets #{at(reset)}",
        "secondary, 10080 min window: 50% left, resets #{at(reset + 86_400)}",
        "wait until #{at(reset + 60)}: 5-hour limit: 12% left, resets #{at(reset)}"
      ])
    end

    it "says stop when the weekly bucket is low" do
      login
      reset = Time.now.to_i + 86_400
      session(primary: { used_percent: 99, window_minutes: 10_080, resets_at: reset })
      out, err, status = run("quota")
      expect(status.exitstatus).to eq(0), err
      expect(out.lines.last.chomp).to eq("stop: weekly limit: 1% left, resets #{at(reset)}")
    end
  end

  describe "login with the codex runner" do
    it "runs codex login --device-auth with the network, mounting only the codex home" do
      out, err, status = run("login", engine: recording_engine)
      expect(status.exitstatus).to eq(0), err + out
      argv = engine_argv
      expect(argv.count("-v")).to eq(1)
      expect(values_of(argv, "-v")).to eq([ "#{home}:#{home}:rw" ])
      expect(values_of(argv, "-e")).to eq([ "CODEX_HOME=#{home}" ])
      expect(argv).not_to include("--network")
      expect(argv.last(4)).to eq(%w[triage-test codex login --device-auth])
      expect(File.stat(home).mode & 0o777).to eq(0o700)
    end

    it "writes the static config into the home before the login runs" do
      FileUtils.mkdir_p(home, mode: 0o700)
      File.write(File.join(home, "config.toml"), "approval_policy = \"on-request\"\n")

      _, err, status = run("login", engine: recording_engine)

      expect(status.exitstatus).to eq(0), err
      expect(File.read(File.join(home, "config.toml"))).to eq(File.read(Triage::Processor::CodexHome::CONFIG_PATH))
    end
  end

  describe "with the claude runner" do
    let(:claude_home) { File.join(root, "claude-home") }
    let(:limits) { File.join(root, "ctl", "claude-limits.json") }

    def claude_login
      FileUtils.mkdir_p(claude_home, mode: 0o700)
      File.write(File.join(claude_home, ".credentials.json"), JSON.generate(claudeAiOauth: { accessToken: "a" * 30 }))
    end

    it "runs claude auth login in a terminal, mounting only the claude home" do
      out, err, status = run("login", runner: "claude", engine: recording_engine)
      expect(status.exitstatus).to eq(0), err + out
      argv = engine_argv
      expect(argv).to include("-it")
      expect(argv).not_to include("--network")
      expect(values_of(argv, "-v")).to eq([ "#{claude_home}:#{claude_home}:rw" ])
      expect(values_of(argv, "-e")).to eq([ "CLAUDE_CONFIG_DIR=#{claude_home}" ])
      expect(argv.drop(argv.index("triage-test"))).to eq(
        [ "triage-test", "env", *Triage::Processor::ClaudeHome::CLI_ENV, "claude", "auth", "login" ]
      )
      expect(File.stat(claude_home).mode & 0o777).to eq(0o700)
    end

    it "asks for a login before the quota" do
      out, err, status = run("quota", runner: "claude")
      expect(status.exitstatus).to eq(1)
      expect(err).to include("triage_box: claude login .credentials.json is missing, run: task triage-login")
      expect(out).to be_empty
    end

    it "says go before any limits are recorded" do
      claude_login
      out, err, status = run("quota", runner: "claude")
      expect(status.exitstatus).to eq(0), err
      expect(out).to eq("no claude limits recorded yet: go\n")
    end

    it "prints each recorded window with its minutes and what the processor would do" do
      claude_login
      reset = Time.now.to_i + 3600
      FileUtils.mkdir_p(File.dirname(limits))
      File.write(limits, JSON.generate(
        five_hour: { utilization: 0.875, resets_at: reset, status: "allowed_warning" },
        seven_day: { utilization: 0.5, resets_at: reset + 86_400, status: "allowed" }
      ))
      out, err, status = run("quota", runner: "claude")
      expect(status.exitstatus).to eq(0), err
      expect(out.lines.map(&:chomp)).to eq([
        "five_hour, 300 min window: 12% left, resets #{at(reset)}",
        "seven_day, 10080 min window: 50% left, resets #{at(reset + 86_400)}",
        "wait until #{at(reset + 60)}: 5-hour limit: 12% left, resets #{at(reset)}"
      ])
    end
  end

  it "probes the first allowed host of the runner with nettest" do
    { nil => "chatgpt.com", "agy" => "daily-cloudcode-pa.googleapis.com" }.each do |runner, host|
      out, err, status = run("nettest", runner:, engine: recording_engine)
      expect(status.exitstatus).to eq(1), err + out
      script = values_of(engine_argv, "-c").last
      expect(script).to include("https://#{host}/"), runner.inspect
      expect(out).to include("#{host} reached through the proxy: FAILED")
    end
  end

  it "reads agy's quota with TRIAGE_RUNNER=agy, checking agy's login first" do
    login
    out, err, status = run("quota", runner: "agy")
    expect(status.exitstatus).to eq(1)
    expect(err).to include("triage_box: agy login token is missing, run: task triage-login")
    expect(out).to be_empty
  end
end
