require "rails_helper"

RSpec.describe FeatureStats::Cycles do
  before do
    { 16 => "2025-06-01", 17 => "2025-06-01", 18 => "2025-06-01", 19 => "2026-06-01" }.each do |n, d|
      create(:release_tag, name: "REL_#{n}_BETA1", released_at: Time.utc(*d.split("-").map(&:to_i)) - (19 - n).years)
    end
  end

  it "pg20 starts at REL_19_BETA1" do
    expect(described_class.find("pg20").starts_at).to eq(ReleaseTag.find_by(name: "REL_19_BETA1").released_at)
    expect(described_class.find("pg19").ends_at).to eq(ReleaseTag.find_by(name: "REL_19_BETA1").released_at)
  end

  it "current cycle is open ended" do
    expect(described_class.current.key).to eq("pg20")
    expect(described_class.current.ends_at).to be_nil
    expect(described_class.all.map(&:key)).to eq(%w[pg20 pg19 pg18 pg17 last90])
  end

  it "last90 starts 90 days ago" do
    c = described_class.find("last90")
    expect(c.starts_at).to be_within(1.minute).of(90.days.ago)
    expect(c.ends_at).to be_nil
  end

  it "maps times to named cycles" do
    expect(described_class.for_time(1.day.ago).key).to eq("pg20")
    expect(described_class.for_time(Time.utc(1990))).to be_nil
  end
end
