require "rails_helper"

RSpec.describe Triage::Processor::ClaudeQuota do
  let(:root) { Dir.mktmpdir("claudequota") }
  let(:home) { Triage::Processor::ClaudeHome.new(root: root) }
  let(:config) { Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, runner: "claude") }
  let(:quota) { described_class.new(config: config, claude_home: home) }
  let(:now) { Time.utc(2026, 12, 1, 15, 0, 0) }

  after { FileUtils.rm_rf(root) }

  def store(type, utilization, reset, status = "allowed")
    home.record_limits([ { "rateLimitType" => type, "utilization" => utilization, "resetsAt" => reset.to_i, "status" => status } ])
  end

  it "goes without a file" do
    expect(quota.read).to eq({})
    expect(quota.decide({}, now: now)).to eq([ :go ])
    expect(quota.missing({})).to eq([])
  end

  it "waits when the 5-hour window is nearly used" do
    reset = now + 3600
    store("five_hour", 0.9, reset)
    buckets = quota.read
    expect(buckets["five_hour"].window_minutes).to eq(300)
    expect(buckets["five_hour"].reset_at).to eq(reset)
    decision = quota.decide(buckets, now: now)
    expect(decision[0]).to eq(:wait)
    expect(decision[1]).to eq(reset + 60)
    expect(decision[2]).to match(/5-hour limit: 9% left/)
  end

  it "stops when the weekly window is nearly used" do
    store("seven_day", 0.98, now + 86_400)
    buckets = quota.read
    expect(buckets["seven_day"].window_minutes).to eq(10_080)
    decision = quota.decide(buckets, now: now)
    expect(decision[0]).to eq(:stop)
    expect(decision[1]).to match(/weekly limit: 2% left/)
  end

  it "waits on a rejected 5-hour window with a future reset" do
    store("five_hour", nil, now + 1800, "rejected")
    expect(quota.decide(quota.read, now: now)[0]).to eq(:wait)
  end

  it "goes on a rejected window whose reset has passed" do
    store("seven_day", nil, now - 60, "rejected")
    expect(quota.decide(quota.read, now: now)).to eq([ :go ])
  end

  it "treats seven_day_ variants as weekly" do
    store("seven_day_opus", 0.99, now + 86_400)
    expect(quota.read["seven_day_opus"].window_minutes).to eq(10_080)
    expect(quota.decide(quota.read, now: now)[0]).to eq(:stop)
  end

  it "ignores overage and unknown types" do
    store("overage", 0.99, now + 3600)
    store("nosuch", 0.99, now + 3600)
    expect(quota.read).to eq({})
  end
end
