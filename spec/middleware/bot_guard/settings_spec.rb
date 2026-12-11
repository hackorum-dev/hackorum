require "rails_helper"

RSpec.describe BotGuard::Settings do
  it "derives caps from 5 threads" do
    s = described_class.from_env({}, max_threads: 5)

    expect(s).to have_attributes(
      nonmember_cap: 4, untrusted_cap: 2, low_cap: 1, pow_bits: 15, verify_ttl: 604_800, visitor_cap: 2, verify_ua_mode: :on,
      verify_ua_max: 60, verify_ua_ips: 40, cluster_ips: 8,
      flag_for: 600, regular_rpm: 120, crawler_rpm: 30, mode: :on, cluster_mode: :log
    )
  end

  it "clamps with one thread" do
    s = described_class.from_env({}, max_threads: 1)

    expect(s).to have_attributes(nonmember_cap: 1, untrusted_cap: 1, low_cap: 1)
  end

  it "clamps with three threads" do
    s = described_class.from_env({}, max_threads: 3)

    expect(s).to have_attributes(nonmember_cap: 2, untrusted_cap: 2, low_cap: 1)
  end

  it "reads overrides" do
    env = { "BOT_GUARD" => "log", "BOT_GUARD_UNTRUSTED" => "3", "BOT_GUARD_MIN_VERSIONS" => "chrome:140,safari:19" }
    s = described_class.from_env(env, max_threads: 5)

    expect(s).to have_attributes(mode: :log, untrusted_cap: 3, min_versions: { "chrome" => 140, "safari" => 19 })
  end

  it "reads proof overrides" do
    env = { "BOT_GUARD_POW_BITS" => "8", "BOT_GUARD_VERIFY_UA" => "log", "BOT_GUARD_VISITOR_CAP" => "3" }
    s = described_class.from_env(env, max_threads: 5)

    expect(s).to have_attributes(pow_bits: 8, verify_ua_mode: :log, visitor_cap: 3)
  end

  it "falls back on junk with a warning" do
    allow(Rails.logger).to receive(:warn)
    expect(described_class.from_env({ "BOT_GUARD" => "maybe" }, max_threads: 5).mode).to eq(:on)
    expect(described_class.from_env({ "BOT_GUARD_CLUSTER" => "sure" }, max_threads: 5).cluster_mode).to eq(:log)
    expect(Rails.logger).to have_received(:warn).with(/bot_guard unknown mode BOT_GUARD="maybe"/)
    expect(Rails.logger).to have_received(:warn).with(/bot_guard unknown mode BOT_GUARD_CLUSTER="sure"/)
  end

  it "warns once per junk value" do
    allow(Rails.logger).to receive(:warn)
    2.times { described_class.from_env({ "BOT_GUARD" => "perhaps" }, max_threads: 5) }
    expect(Rails.logger).to have_received(:warn).with(/"perhaps"/).once
  end

  it "parses mode words loosely" do
    mode = ->(v) { described_class.from_env({ "BOT_GUARD" => v, "BOT_GUARD_CLUSTER" => v }, max_threads: 5) }

    %w[Off false 0 no OFF].each { |v| expect(mode.(v)).to have_attributes(mode: :off, cluster_mode: :off) }
    %w[on True 1 yes].each { |v| expect(mode.(v)).to have_attributes(mode: :on, cluster_mode: :on) }
    expect(mode.(" LOG ")).to have_attributes(mode: :log, cluster_mode: :log)
  end

  it "keeps defaults silently when unset or blank" do
    allow(Rails.logger).to receive(:warn)
    s = described_class.from_env({ "BOT_GUARD" => "", "BOT_GUARD_CLUSTER" => " " }, max_threads: 5)

    expect(s).to have_attributes(mode: :on, cluster_mode: :log)
    expect(Rails.logger).not_to have_received(:warn)
  end

  it "keeps its constants to itself" do
    expect(BotGuard.const_defined?(:MODES, false)).to be(false)
    expect(BotGuard.const_defined?(:DEFAULT_MIN_VERSIONS, false)).to be(false)
  end
end
