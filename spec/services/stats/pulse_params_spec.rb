require "rails_helper"

RSpec.describe Stats::PulseParams do
  it "defaults to weekly, all series" do
    p = described_class.new(params: {})
    expect(p.gran).to eq("week")
    expect(p.group).to eq("all")
  end

  it "accepts the whitelisted values and ignores the rest" do
    p = described_class.new(params: { gran: "month", group: "code" })
    expect(p.gran).to eq("month")
    expect(p.group).to eq("code")
    p = described_class.new(params: { gran: "day", group: "people" })
    expect(p.gran).to eq("week")
    expect(p.group).to eq("all")
  end
end
