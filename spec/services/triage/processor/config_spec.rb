require "rails_helper"

RSpec.describe Triage::Processor::Config do
  let(:dir) { Dir.mktmpdir("cfg") }
  let(:base) { YAML.load_file(described_class::DEFAULT_PATH) }

  after { FileUtils.rm_rf(dir) }

  def write(data)
    File.join(dir, "c.yml").tap { |p| File.write(p, YAML.dump(data)) }
  end

  def with_section(name, changes) = base.merge(name => base[name].merge(changes))

  def claude(overrides = {}) = described_class.load(described_class::DEFAULT_PATH, { runner: "claude" }.merge(overrides))

  it "ships codex as the runner with the sandbox preflight on" do
    c = described_class.load
    expect(c.runner).to eq("codex")
    expect(c.allow_hosts).to eq(%w[chatgpt.com auth.openai.com])
    expect(c.sandbox_preflight).to be(true)
    expect(c.keep_jobs).to be(false)
  end

  it "limits sandbox exceptions to the runner and engine that need them" do
    codex = described_class.load
    expect(codex.agent_args("/usr/bin/podman")).to eq([])
    expect(codex.agent_args("docker")).to eq(%w[--security-opt seccomp=unconfined])
    expect(claude.agent_args("podman")).to eq(%w[--security-opt unmask=ALL])
    expect(claude.agent_args("docker")).to eq(%w[--security-opt seccomp=unconfined --security-opt systempaths=unconfined])
  end

  it "rejects a missing engine or invalid arguments even for an inactive runner" do
    args = base.fetch("agent_container_args")
    args.fetch("claude").delete("docker")
    expect { described_class.load(write(base)) }.to raise_error(described_class::Error, /agent_container_args/)
    args["claude"]["docker"] = [ 1 ]
    expect { described_class.load(write(base)) }.to raise_error(described_class::Error, /agent_container_args/)
  end

  it "reads the active section only for the runner's settings" do
    file = write(with_section("codex", "effort" => "low", "min_5h" => 0.5).merge("claude" => base["claude"].merge("effort" => "medium")))
    codex = described_class.load(file)
    expect([ codex.effort, codex.min_5h ]).to eq([ "low", 0.5 ])
    other = described_class.load(file, runner: "claude")
    expect([ other.effort, other.min_5h, other.model ]).to eq([ "medium", 0.15, "claude-opus-5-5" ])
    expect(codex.turn_timeout_s).to eq(other.turn_timeout_s)
  end

  it "ignores nil overrides and applies the others to the runner they choose" do
    c = described_class.load(described_class::DEFAULT_PATH, runner: nil, effort: nil, model: nil, on_limit: nil)
    expect([ c.runner, c.effort ]).to eq(%w[codex high])
    c = claude(effort: "low", turn_timeout_s: 60, on_limit: "stop")
    expect([ c.claude["effort"], c.codex["effort"], c.turn_timeout_s, c.on_limit ]).to eq([ "low", "high", 60, "stop" ])
    c = described_class.load(described_class::DEFAULT_PATH, effort: "medium", model: "gpt-x")
    expect([ c.model, c.effort, c.claude["model"] ]).to eq(%w[gpt-x medium claude-opus-5-5])
  end

  it "switches the runner from the file" do
    expect(described_class.load(write(base.merge("runner" => "claude"))).model).to eq("claude-opus-5-5")
    expect(described_class.load(write(base.merge("runner" => "claude")), runner: "codex").model).to eq("gpt-6.2-sol")
  end

  it "rejects an unknown runner" do
    expect { described_class.load(described_class::DEFAULT_PATH, runner: "nosuch") }
      .to raise_error(described_class::Error, /invalid value for runner: "nosuch"/)
    expect { described_class.load(described_class::DEFAULT_PATH, runner: "nosuch", effort: "low") }
      .to raise_error(described_class::Error, /runner/)
    expect { described_class.load(write(base.merge("runner" => "nosuch"))) }.to raise_error(described_class::Error, /runner/)
    expect { described_class.load.merge(runner: "x") }.to raise_error(described_class::Error, /runner/)
    expect { described_class.load(described_class::DEFAULT_PATH, runner: "agy") }.to raise_error(described_class::Error, /runner/)
  end

  describe "the claude runner" do
    it "answers from its section" do
      c = claude
      expect(c.runner).to eq("claude")
      expect(c.allow_hosts).to eq(%w[api.anthropic.com platform.claude.com])
      expect(c.pattern(:refused)).to match("API Error: Claude Code is unable to respond to this request, which appears to violate our Usage Policy")
      expect(c.pattern(:sandbox)).to match("sandbox required but unavailable: socat not installed")
      expect(c.pattern(:capacity)).not_to match("529")
    end

    it "requires the section and rejects unknown settings" do
      expect { described_class.load(write(base.except("claude"))) }.to raise_error(described_class::Error, /missing setting claude/)
      expect { described_class.load(write(with_section("claude", "nosuch" => 1))) }
        .to raise_error(described_class::Error, /claude: unknown setting nosuch/)
    end
  end

  describe "the codex cyber access program" do
    it "is unset by default and nil for claude" do
      expect(described_class.load.access_program).to be_nil
      with_env("TRIAGE_CODEX_ACCESS_PROGRAM" => "daybreak_blue") { expect(claude.access_program).to be_nil }
    end

    it "comes from the codex section or from TRIAGE_CODEX_ACCESS_PROGRAM, which wins" do
      with_codex = base.merge("codex" => base["codex"].merge("access_program" => "standard"))
      expect(described_class.load(write(with_codex)).access_program).to eq("standard")
      with_env("TRIAGE_CODEX_ACCESS_PROGRAM" => "daybreak_red") do
        expect(described_class.load(write(with_codex)).access_program).to eq("daybreak_red")
        expect(described_class.load.access_program).to eq("daybreak_red")
      end
      with_env("TRIAGE_CODEX_ACCESS_PROGRAM" => "") { expect(described_class.load.access_program).to be_nil }
    end

    it "refuses an unknown program, from the file or the env" do
      bad = base.merge("codex" => base["codex"].merge("access_program" => "gold"))
      expect { described_class.load(write(bad)) }.to raise_error(described_class::Error, /access_program/)
      with_env("TRIAGE_CODEX_ACCESS_PROGRAM" => "gold") do
        expect { described_class.load }.to raise_error(described_class::Error, 'TRIAGE_CODEX_ACCESS_PROGRAM: invalid value: "gold"')
      end
    end

    it "is kept by merge" do
      c = with_env("TRIAGE_CODEX_ACCESS_PROGRAM" => "daybreak_blue") { described_class.load }
      expect(c.merge(effort: "low").access_program).to eq("daybreak_blue")
    end
  end

  describe "TRIAGE_RUNNER" do
    it "picks the runner like an override, and the overrides go to its section" do
      with_env("TRIAGE_RUNNER" => "claude") do
        expect(described_class.load(write(base.merge("runner" => "codex"))).runner).to eq("claude")
        expect(described_class.load(described_class::DEFAULT_PATH, effort: "low").claude["effort"]).to eq("low")
      end
    end

    it "loses to a runner override and is ignored when empty" do
      with_env("TRIAGE_RUNNER" => "claude") do
        expect(described_class.load(described_class::DEFAULT_PATH, runner: "codex").runner).to eq("codex")
        expect(described_class.load(described_class::DEFAULT_PATH, "runner" => "codex").runner).to eq("codex")
        expect(described_class.load(described_class::DEFAULT_PATH, runner: nil).runner).to eq("claude")
      end
      with_env("TRIAGE_RUNNER" => "") { expect(described_class.load.runner).to eq("codex") }
    end

    it "is checked like any runner value, unless an override wins" do
      with_env("TRIAGE_RUNNER" => "nosuch") do
        expect { described_class.load }.to raise_error(described_class::Error, 'TRIAGE_RUNNER: invalid value for runner: "nosuch"')
        expect(described_class.load(described_class::DEFAULT_PATH, runner: "claude").runner).to eq("claude")
      end
    end

    it "does not reach merge" do
      c = with_env("TRIAGE_RUNNER" => nil) { described_class.load }
      with_env("TRIAGE_RUNNER" => "claude") { expect(c.merge(effort: "low").runner).to eq("codex") }
    end
  end

  describe "concurrency" do
    def load_with(overrides) = described_class.load(described_class::DEFAULT_PATH, overrides)

    it "refuses 0 and allows every runner above 1" do
      expect { load_with(concurrency: 0) }.to raise_error(described_class::Error, /concurrency/)
      %w[codex claude].each { |runner| expect(load_with(runner: runner, concurrency: 4).concurrency).to eq(4) }
    end
  end

  it "rejects an override of a setting that is not overridable" do
    expect { described_class.load(described_class::DEFAULT_PATH, allow_hosts: [ "a" ]) }.to raise_error(described_class::Error, /allow_hosts/)
    expect { described_class.load(described_class::DEFAULT_PATH, "limits" => {}) }.to raise_error(described_class::Error)
  end

  it "rejects a non-string key or a non-map file" do
    File.write("#{dir}/k.yml", "1: x\n")
    expect { described_class.load("#{dir}/k.yml") }.to raise_error(described_class::Error)
    File.write("#{dir}/l.yml", "- a\n")
    expect { described_class.load("#{dir}/l.yml") }.to raise_error(described_class::Error)
  end

  it "requires integer counts" do
    %w[retry_turns max_log_files turn_timeout_s retry_timeout_s heartbeat_s limit_retry_s
       matrix_timeout_s points_timeout_s bisect_timeout_s].each do |key|
      [ 1.5, Float::INFINITY ].each do |bad|
        expect { described_class.load(write(base.merge(key => bad))) }.to raise_error(described_class::Error, /#{key}/)
      end
    end
    expect(described_class.load(write(base.merge("retry_turns" => 0))).retry_turns).to eq(0)
    expect { described_class.load(write(base.merge("max_log_files" => 0))) }.to raise_error(described_class::Error, /max_log_files/)
    %w[limits verify_limits].each do |key|
      bad = base[key].merge("bisect_steps" => 1.5)
      expect { described_class.load(write(base.merge(key => bad))) }.to raise_error(described_class::Error, /#{key}/)
    end
    expect { described_class.load(described_class::DEFAULT_PATH, turn_timeout_s: 1.5) }.to raise_error(described_class::Error, /turn_timeout_s/)
  end

  it "rejects an unknown override" do
    expect { described_class.load(described_class::DEFAULT_PATH, bogus: 1) }.to raise_error(described_class::Error, /bogus/)
  end

  it "rejects an unknown key in the file or a section" do
    expect { described_class.load(write(base.merge("bogus" => 1))) }.to raise_error(described_class::Error, /bogus/)
    expect { described_class.load(write(base.merge("effort" => "high"))) }.to raise_error(described_class::Error, /unknown setting effort/)
    expect { described_class.load(write(with_section("codex", "skip_permissions" => true))) }
      .to raise_error(described_class::Error, /codex: unknown setting skip_permissions/)
    expect { described_class.load(write(base.merge("agy" => {}))) }.to raise_error(described_class::Error, /unknown setting agy/)
  end

  it "rejects a missing key, section or section key" do
    expect { described_class.load(write(base.except("on_limit"))) }.to raise_error(described_class::Error, /on_limit/)
    %w[runner codex claude].each do |key|
      expect { described_class.load(write(base.except(key))) }.to raise_error(described_class::Error, /missing setting #{key}/)
    end
    expect { described_class.load(write(base.merge("codex" => base["codex"].except("model")))) }
      .to raise_error(described_class::Error, /codex: missing setting model/)
    expect { described_class.load(write(base.merge("claude" => base["claude"].except("effort")))) }
      .to raise_error(described_class::Error, /claude: missing setting effort/)
  end

  it "rejects a section that is not a map" do
    expect { described_class.load(write(base.merge("claude" => [ "a" ]))) }.to raise_error(described_class::Error, /claude/)
    expect { described_class.load(write(base.merge("codex" => nil)), effort: "low") }.to raise_error(described_class::Error, /codex/)
  end

  it "rejects a missing file" do
    expect { described_class.load("#{dir}/nope.yml") }.to raise_error(described_class::Error)
  end

  it "rejects bad values naming the key" do
    {
      "effort" => "max", "min_5h" => 1.5, "min_weekly" => -0.1, "allow_hosts" => [ "a b" ], "patterns" => { "auth" => [] },
      "model" => ""
    }.each do |key, value|
      %w[codex claude].each do |name|
        expect { described_class.load(write(with_section(name, key => value))) }
          .to raise_error(described_class::Error, /#{name}: invalid value for #{key}/)
      end
    end
    {
      "on_limit" => "sleep", "turn_timeout_s" => 0, "heartbeat_s" => "5", "limits" => { "custom_builds" => 1 }
    }.each do |key, value|
      expect { described_class.load(write(base.merge(key => value))) }.to raise_error(described_class::Error, /#{key}/)
    end
    expect { described_class.load(described_class::DEFAULT_PATH, effort: "max") }.to raise_error(described_class::Error, /invalid value for effort/)
    expect { described_class.load(write(with_section("codex", "allow_hosts" => [ "a/b" ]))) }.to raise_error(described_class::Error, /allow_hosts/)
    expect { described_class.load(write(with_section("claude", "allow_hosts" => [ "" ]))) }.to raise_error(described_class::Error, /allow_hosts/)
    {
      "keep_jobs" => [ "no", nil ], "sandbox_preflight" => [ 1, nil ], "min_free_gb" => [ -1, 1.5 ],
      "parked_keep_s" => [ 0, "1" ], "agent_container_args" => [ "--x", [ "" ], [ "a\nb" ], [ 1 ], nil ],
      "agent_api" => [ "https://hackorum.dev/api/v1" ]
    }.each do |key, values|
      values.each do |value|
        expect { described_class.load(write(base.merge(key => value))) }.to raise_error(described_class::Error, /#{key}/)
      end
    end
  end

  describe "#merge" do
    it "returns a checked copy with the changes, a runner's settings in its section" do
      c = claude(effort: "medium")
      low = c.merge(model: "claude-x")
      expect([ low.model, low.effort, c.model, low.codex ]).to eq([ "claude-x", "medium", "claude-opus-5-5", c.codex ])
      expect(c.merge(keep_jobs: true).keep_jobs).to be(true)
      expect { c.merge(effort: "max") }.to raise_error(described_class::Error, /effort/)
    end

    it "switches the runner before it applies the other changes" do
      c = described_class.load.merge(runner: "claude", model: "claude-z")
      expect([ c.runner, c.model, c.codex["model"] ]).to eq(%w[claude claude-z gpt-6.2-sol])
    end
  end

  describe "#allow" do
    it "lists the active runner's hosts with port 443, and no hackorum host" do
      expect(described_class.load.allow).to eq(%w[chatgpt.com:443 auth.openai.com:443])
      allow = claude.allow
      expect(allow).to eq(%w[api.anthropic.com:443 platform.claude.com:443])
      expect((allow + described_class.load.allow).grep(/hackorum/)).to be_empty
    end

    it "keeps an explicit port and drops duplicates" do
      c = described_class.load(write(with_section("codex", "allow_hosts" => [ "a.example:8443", "b.example", "b.example:443" ])))
      expect(c.allow).to eq([ "a.example:8443", "b.example:443" ])
    end
  end

  describe "#pattern" do
    it "matches case-insensitively" do
      c = claude
      expect(c.pattern(:usage_limit)).to match("You've hit your LIMIT")
      expect(c.pattern("auth")).to match("Please run /LOGIN")
      expect(c.pattern(:auth)).not_to match("all fine")
    end

    it "uses the codex patterns for codex" do
      c = described_class.load
      expect(c.pattern(:auth)).to match("unexpected status 401 Unauthorized")
      expect(c.pattern(:auth)).to match("Your access token could not be refreshed. Please log in again.")
      expect(c.pattern(:auth)).to match("Not logged in")
      expect(c.pattern(:usage_limit)).to match("You've hit your usage limit.")
      expect(c.pattern(:usage_limit)).to match("rate_limit_reached")
      expect(c.pattern(:capacity)).to match("503 Service Unavailable")
      expect(c.pattern(:capacity)).to match("Server is busy, try again later")
      expect(c.pattern(:sandbox)).to match("bwrap: setting up uid map: Permission denied")
    end

    it "does not take the digits of an id for a status code with codex" do
      c = described_class.load
      text = "stream error (request id: req_4015cf2e, cf-ray: 8e503a2b3c4d5e6f-FRA)"
      %i[auth capacity usage_limit sandbox].each { |kind| expect(c.pattern(kind)).not_to match(text), kind.to_s }
      expect(c.patterns.values.flatten).not_to include("401", "503")
    end

    it "matches strings literally" do
      c = described_class.load(write(with_section("codex", "patterns" => base["codex"]["patterns"].merge("auth" => [ "a.c" ]))))
      expect(c.pattern(:auth)).to match("xa.cx")
      expect(c.pattern(:auth)).not_to match("abc")
    end

    it "takes codex's cybersecurity flag for a refusal" do
      text = "This content was flagged for possible cybersecurity risk. If this seems wrong, try rephrasing your request."
      expect(described_class.load.pattern(:refused)).to match(text)
    end

    it "loads a section without refusal patterns, whose refusal pattern matches nothing" do
      patterns = base["codex"]["patterns"].except("refused")
      c = described_class.load(write(with_section("codex", "patterns" => patterns)))
      [ "", "flagged for possible cybersecurity risk", "anything" ].each { |text| expect(c.pattern(:refused)).not_to match(text) }
    end

    it "rejects an unknown or empty pattern list" do
      { "refusd" => [ "x" ], "refused" => [] }.each do |key, list|
        patterns = base["codex"]["patterns"].merge(key => list)
        expect { described_class.load(write(with_section("codex", "patterns" => patterns))) }
          .to raise_error(described_class::Error, /invalid value for patterns/), key
      end
    end
  end
end
