require "rails_helper"

RSpec.describe BotGuard::VisitorCookie do
  let(:jar) { ActionDispatch::Request.new(Rails.application.env_config.merge("rack.input" => StringIO.new)).cookie_jar }
  let(:t) { Time.zone.at(1_800_000_000) }
  let(:id) { "a" * 32 }

  it "round-trips a verified visitor" do
    v = described_class::Visitor.new(id:, first_seen: t, verified_at: t + 5)
    described_class.write(jar, v)

    expect(described_class.read(jar, t + 10)).to eq(v)
  end

  it "issues an unverified visitor" do
    v = described_class.issue(jar, t)

    expect(v).to have_attributes(first_seen: t, verified_at: nil)
    expect(described_class.read(jar, t)).to eq(v)
  end

  it "reads a two-part cookie as unverified" do
    jar.signed["hk_v"] = "#{id}.#{t.to_i}"

    expect(described_class.read(jar, t)).to eq(described_class::Visitor.new(id:, first_seen: t, verified_at: nil))
  end

  it "rejects a future first_seen or verified_at" do
    jar.signed["hk_v"] = "#{id}.#{t.to_i + 5}"
    expect(described_class.read(jar, t)).to be_nil

    jar.signed["hk_v"] = "#{id}.#{t.to_i}.#{t.to_i + 5}"
    v = described_class.read(jar, t)
    expect(v).not_to be_nil
    expect(v.verified?(t, 604_800)).to be(false)
  end

  it "expires verification after ttl" do
    v = described_class::Visitor.new(id:, first_seen: t, verified_at: t)

    expect(v.verified?(t + 604_800, 604_800)).to be(true)
    expect(v.verified?(t + 604_801, 604_800)).to be(false)
  end
end
