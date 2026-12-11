require "rails_helper"

RSpec.describe BotGuard::UaClusters do
  let(:t) { Time.at(1_000_000) }
  let(:ua) { "Mozilla/5.0 test" }
  subject(:clusters) { described_class.new(window: 60, ips: 3, flag_for: 600) }

  it "flags above the threshold" do
    3.times { |i| expect(clusters.observe(ua, "b#{i}", t)).to be(false) }
    expect(clusters.observe(ua, "b3", t)).to be(true)
    expect(clusters.flagged?(ua, t)).to be(true)
  end

  it "counts a bucket once" do
    10.times { expect(clusters.observe(ua, "b0", t)).to be(false) }
    expect(clusters.flagged?(ua, t)).to be(false)
  end

  it "returns true only on the flagging call" do
    4.times { |i| clusters.observe(ua, "b#{i}", t) }
    expect(clusters.observe(ua, "b9", t)).to be(false)
  end

  it "forgets old buckets" do
    3.times { |i| clusters.observe(ua, "b#{i}", t) }
    expect(clusters.observe(ua, "b3", t + 61)).to be(false)
    expect(clusters.flagged?(ua, t + 61)).to be(false)
  end

  it "unflags after flag_for" do
    4.times { |i| clusters.observe(ua, "b#{i}", t) }
    expect(clusters.flagged?(ua, t + 599)).to be(true)
    expect(clusters.flagged?(ua, t + 601)).to be(false)
  end

  it "logs an unflag once" do
    allow(Rails.logger).to receive(:info)
    4.times { |i| clusters.observe(ua, "b#{i}", t) }
    clusters.flagged?(ua, t + 599)
    expect(Rails.logger).not_to have_received(:info)

    2.times { expect(clusters.flagged?(ua, t + 601)).to be(false) }
    clusters.observe(ua, "b0", t + 602)
    expect(Rails.logger).to have_received(:info).with("bot_guard unflagged ua=#{ua.inspect}").once
  end

  it "logs an unflag seen by observe" do
    allow(Rails.logger).to receive(:info)
    4.times { |i| clusters.observe(ua, "b#{i}", t) }
    expect(clusters.observe(ua, "b0", t + 601)).to be(false)
    expect(Rails.logger).to have_received(:info).with(/\Abot_guard unflagged/).once
  end

  it "needs enough hits too" do
    c = described_class.new(window: 60, ips: 3, flag_for: 600, hits: 5)
    4.times { |i| expect(c.observe(ua, "b#{i}", t)).to be(false) }
    expect(c.observe(ua, "b0", t)).to be(false)
    expect(c.observe(ua, "b0", t)).to be(true)
  end

  it "logs its own unflag event" do
    c = described_class.new(window: 60, ips: 3, flag_for: 600, unflag_event: "verify_unflagged")
    allow(Rails.logger).to receive(:info)
    4.times { |i| c.observe(ua, "b#{i}", t) }
    c.flagged?(ua, t + 601)
    expect(Rails.logger).to have_received(:info).with("bot_guard verify_unflagged ua=#{ua.inspect}").once
  end

  it "bounds memory" do
    small = described_class.new(window: 60, ips: 3, flag_for: 600, max_uas: 10)
    50.times { |i| small.observe("ua#{i}", "b", t) }
    expect(small.size).to be <= 10
  end
end

RSpec.describe "BotGuard.ip_bucket" do
  it "keeps ipv4" do
    expect(BotGuard.ip_bucket("203.0.113.9")).to eq("203.0.113.9")
  end

  it "masks ipv6 to /64" do
    expect(BotGuard.ip_bucket("2001:db8:1:2:3:4:5:6")).to eq("2001:db8:1:2::")
  end

  it "returns junk as is" do
    expect(BotGuard.ip_bucket("junk")).to eq("junk")
  end
end
