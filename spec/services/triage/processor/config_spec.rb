require "rails_helper"

RSpec.describe Triage::Processor::Config do
  let(:dir) { Dir.mktmpdir("cfg") }
  let(:base) { YAML.load_file(described_class::DEFAULT_PATH) }

  after { FileUtils.rm_rf(dir) }

  def write(data)
    File.join(dir, "c.yml").tap { |p| File.write(p, YAML.dump(data)) }
  end

  it "loads the shipped defaults" do
    c = described_class.load
    expect(c.model_prefix).to eq("claude-opus-5-5")
    expect(c.effort).to eq("high")
    expect(c.model).to eq("claude-opus-5-5-high")
    expect(c.turn_timeout_s).to eq(3600)
    expect(c.on_limit).to eq("wait")
    expect(c.min_5h).to eq(0.15)
    expect(c.limits).to eq("custom_builds" => 3, "build_timeout_s" => 900, "bisect_steps" => 12)
    expect(c.verify_limits).to eq("custom_builds" => 40, "build_timeout_s" => 1800, "bisect_steps" => 12)
    expect(c.verify_bisect).to be(true)
    expect(c.max_log_files).to eq(30)
    expect(c.allow_hosts).to eq(%w[daily-cloudcode-pa.googleapis.com cloudcode-pa.googleapis.com www.googleapis.com
                                   oauth2.googleapis.com])
    expect(c.skip_permissions).to be(false)
    expect(c.sandbox_preflight).to be(true)
    expect(c.agent_container_args).to eq(%w[--security-opt seccomp=unconfined --security-opt systempaths=unconfined])
    expect(c.keep_jobs).to be(false)
    expect(c.min_free_gb).to eq(20)
    expect(c.parked_keep_s).to eq(86_400)
    expect(c.patterns["auth"]).to eq([ "authentication failed or timed out", "URL to log in", "UNAUTHENTICATED", "invalid_grant" ])
    expect(c.patterns["sandbox"]).to eq([ "sandbox is unavailable", "sandbox unavailable", "Auto mode can't run",
                                          "Auto mode is not available" ])
    expect(c).not_to respond_to(:agent_api)
  end

  it "is frozen" do
    c = described_class.load
    expect(c).to be_frozen
    expect(c.limits).to be_frozen
    expect(c.allow_hosts).to be_frozen
  end

  it "ignores nil overrides and applies others" do
    c = described_class.load(described_class::DEFAULT_PATH, effort: nil, model: nil, on_limit: nil)
    expect(c.effort).to eq("high")
    c = described_class.load(described_class::DEFAULT_PATH, effort: "medium", turn_timeout_s: 60, on_limit: "stop")
    expect(c.model).to eq("claude-opus-5-5-medium")
    expect(c.turn_timeout_s).to eq(60)
    expect(c.on_limit).to eq("stop")
  end

  it "takes an explicit model" do
    expect(described_class.load(described_class::DEFAULT_PATH, model: "claude-x").model).to eq("claude-x")
  end

  it "accepts only the four overridable settings" do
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

  it "rejects an unknown key in the file" do
    expect { described_class.load(write(base.merge("bogus" => 1))) }.to raise_error(described_class::Error, /bogus/)
  end

  it "rejects a missing key" do
    expect { described_class.load(write(base.except("effort"))) }.to raise_error(described_class::Error, /effort/)
  end

  it "rejects a missing file" do
    expect { described_class.load("#{dir}/nope.yml") }.to raise_error(described_class::Error)
  end

  it "rejects bad values naming the key" do
    {
      "effort" => "max", "on_limit" => "sleep", "turn_timeout_s" => 0, "heartbeat_s" => "5",
      "min_5h" => 1.5, "min_weekly" => -0.1, "allow_hosts" => [ "a b" ], "limits" => { "custom_builds" => 1 },
      "patterns" => { "auth" => [] }
    }.each do |key, value|
      expect { described_class.load(write(base.merge(key => value))) }.to raise_error(described_class::Error, /#{key}/)
    end
    expect { described_class.load(described_class::DEFAULT_PATH, effort: "max") }.to raise_error(described_class::Error, /effort/)
    expect { described_class.load(write(base.merge("allow_hosts" => [ "a/b" ]))) }.to raise_error(described_class::Error, /allow_hosts/)
    expect { described_class.load(write(base.merge("allow_hosts" => [ "" ]))) }.to raise_error(described_class::Error, /allow_hosts/)
    {
      "keep_jobs" => [ "no", nil ], "skip_permissions" => [ "yes", nil ], "sandbox_preflight" => [ 1, nil ], "min_free_gb" => [ -1, 1.5 ],
      "parked_keep_s" => [ 0, "1" ], "agent_container_args" => [ "--x", [ "" ], [ "a\nb" ], [ 1 ], nil ],
      "agent_api" => [ "https://hackorum.dev/api/v1" ]
    }.each do |key, values|
      values.each do |value|
        expect { described_class.load(write(base.merge(key => value))) }.to raise_error(described_class::Error, /#{key}/)
      end
    end
  end

  describe "#merge" do
    it "returns a checked copy with the changes" do
      c = described_class.load(described_class::DEFAULT_PATH, effort: "medium")
      low = c.merge(model: "claude-opus-5-5-low")
      expect(low.model).to eq("claude-opus-5-5-low")
      expect(low.effort).to eq("medium")
      expect(c.model).to eq("claude-opus-5-5-medium")
      expect(c.merge(skip_permissions: true).skip_permissions).to be(true)
      expect { c.merge(effort: "max") }.to raise_error(described_class::Error, /effort/)
    end
  end

  describe "#allow" do
    it "lists the allowed hosts with port 443, and no hackorum host" do
      allow = described_class.load.allow
      expect(allow).to eq(%w[daily-cloudcode-pa.googleapis.com:443 cloudcode-pa.googleapis.com:443 www.googleapis.com:443
                             oauth2.googleapis.com:443])
      expect(allow.grep(/hackorum/)).to be_empty
    end

    it "keeps an explicit port and drops duplicates" do
      c = described_class.load(write(base.merge("allow_hosts" => [ "a.example:8443", "b.example", "b.example:443" ])))
      expect(c.allow).to eq([ "a.example:8443", "b.example:443" ])
    end
  end

  describe "#pattern" do
    it "matches case-insensitively" do
      c = described_class.load
      expect(c.pattern(:usage_limit)).to match("You have exhausted your quota on this model.")
      expect(c.pattern(:usage_limit)).to match("resource_exhausted")
      expect(c.pattern(:capacity)).to match("MODEL_CAPACITY_EXHAUSTED")
      expect(c.pattern("auth")).to match("URL to log in:")
      expect(c.pattern(:auth)).not_to match("all fine")
    end

    it "matches strings literally" do
      c = described_class.load(write(base.merge("patterns" => base["patterns"].merge("auth" => [ "a.c" ]))))
      expect(c.pattern(:auth)).to match("xa.cx")
      expect(c.pattern(:auth)).not_to match("abc")
    end

    it "raises KeyError for an unknown kind" do
      expect { described_class.load.pattern(:nope) }.to raise_error(KeyError)
    end
  end
end
