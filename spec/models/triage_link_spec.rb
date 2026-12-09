require "rails_helper"

RSpec.describe TriageLink do
  it "stores a pair once, low id first, and keeps the stronger evidence" do
    a, b = create(:topic), create(:topic)
    described_class.upsert_pair!(b.id, a.id, evidence: "judged", source: "agent")
    described_class.upsert_pair!(a.id, b.id, evidence: "same_fix", source: "server", details: { "sha" => "abc" })
    described_class.upsert_pair!(b.id, a.id, evidence: "same_signature", source: "server")
    link = described_class.sole
    expect([ link.topic_id, link.other_topic_id ]).to eq([ a.id, b.id ].sort)
    expect(link).to have_attributes(evidence: "same_fix", source: "server", details: { "sha" => "abc" })
    expect(described_class.for_topic(b.id)).to eq([ link ])
    expect(link.other(a.id)).to eq(b.id)
  end

  it "keeps a human link over agent evidence" do
    a, b = create_list(:topic, 2)
    described_class.upsert_pair!(a.id, b.id, evidence: "human", source: "human")
    described_class.upsert_pair!(a.id, b.id, evidence: "same_fix", source: "server")
    expect(described_class.sole).to have_attributes(evidence: "human", source: "human")
  end

  it "is a same bug link unless told otherwise" do
    a, b = create_list(:topic, 2)
    link = described_class.upsert_pair!(a.id, b.id, evidence: "judged", source: "agent")
    expect(link.reload.relation).to eq("same_bug")
    link.relation = "fix_together"
    expect(link).to be_valid
    link.relation = "bogus"
    expect(link).not_to be_valid
    expect { link.update_column(:relation, "bogus") }.to raise_error(ActiveRecord::StatementInvalid)
  end

  it "refuses a link of a topic with itself" do
    a = create(:topic)
    expect { described_class.upsert_pair!(a.id, a.id, evidence: "judged", source: "agent") }.to raise_error(ArgumentError)
  end

  it "refuses unknown evidence before writing" do
    a, b = create(:topic), create(:topic)
    expect { described_class.upsert_pair!(a.id, b.id, evidence: "bogus", source: "agent") }.to raise_error(ArgumentError)
    expect(described_class.count).to eq(0)
  end

  it "survives a lost insert race inside an open transaction" do
    a, b = create(:topic), create(:topic)
    existing = described_class.upsert_pair!(a.id, b.id, evidence: "judged", source: "agent")
    calls = 0
    allow(described_class).to receive(:find_or_initialize_by).and_wrap_original do |m, *args, **kw|
      calls += 1
      calls == 1 ? described_class.new(*args, **kw) : m.call(*args, **kw)
    end
    described_class.transaction do
      expect(described_class.upsert_pair!(a.id, b.id, evidence: "judged", source: "agent")).to eq(existing)
    end
    expect(calls).to eq(2)
  end

  describe ".unlink!" do
    it "deletes the pair in either order" do
      a, b = create_list(:topic, 2)
      described_class.upsert_pair!(a.id, b.id, evidence: "judged", source: "agent")
      expect(described_class.unlink!(b.id, a.id)).to be(true)
      expect(described_class.count).to eq(0)
      expect(described_class.unlink!(a.id, b.id)).to be(false)
    end
  end
end
