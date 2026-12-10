require "rails_helper"

RSpec.describe AgenticReviews::ThreadReviews do
  let(:topic) { create(:topic) }
  let(:reviewer) { create(:agentic_reviewer, name: "Alpha") }
  let(:other_reviewer) { create(:agentic_reviewer, name: "Beta") }
  let!(:patches) do
    (1..5).map { |i| create(:message, topic: topic, is_patch_submission: true, created_at: 10.days.ago + i.hours) }
  end
  let!(:chatter) { create(:message, topic: topic, created_at: 10.days.ago + 90.minutes) }

  def review(version, r = reviewer, at: nil, findings: [])
    rev = create(:agentic_review, message: patches[version - 1], agentic_reviewer: r,
                                  reviewed_at: at || (5.days.ago + version.hours))
    findings.each_with_index do |(fid, status, attrs), i|
      create(:agentic_review_finding, { agentic_review: rev, position: i, fid: fid, status: status }.merge(attrs || {}))
    end
    rev
  end

  subject(:thread) { described_class.new(topic) }

  describe "patchsets" do
    it "numbers patch messages only" do
      expect(thread.patchsets.map(&:message_id)).to eq(patches.map(&:id))
      expect(thread.version_of(patches[2].id)).to eq(3)
      expect(thread.version_of(chatter.id)).to be_nil
    end
  end

  context "with one reviewer over five patchsets" do
    let!(:r1) do
      review(1, findings: [
        [ "F1", "open", { category: "bug", color: "red", text: "f1 v1" } ],
        [ "F2", "open", { category: "nit", color: "gray", text: "f2 v1" } ],
        [ "F3", "open", { category: "likely_bug", color: "orange", text: "f3" } ]
      ])
    end
    let!(:r3) do
      review(3, findings: [
        [ "F2", "withdrawn", { category: "nit", color: "gray" } ],
        [ "F3", "open", { category: "likely_bug", color: "orange" } ],
        [ "F4", "fixed", { category: "nit", color: "gray" } ]
      ])
    end
    let!(:r4) do
      review(4, findings: [
        [ "F1", "fixed", { category: "bug", color: "red" } ],
        [ "F3", "open", { category: "likely_bug", color: "orange" } ]
      ])
    end
    let!(:r5) do
      review(5, findings: [
        [ "F1", "fixed", { category: "bug", color: "red", text: "f1 v5" } ],
        [ nil, "open", { category: "nit", color: "gray", text: "no fid" } ],
        [ "F3", "open", { category: "likely_bug", color: "orange" } ],
        [ "F2", "open", { category: "bug", color: "red", text: "f2 v5" } ],
        [ "F5", "open", { category: "nit", color: "gray" } ]
      ])
    end

    def row_for(fid)
      thread.history.first.rows.find { |r| r.fid == fid }
    end

    it "builds fid cells" do
      f1 = row_for("F1")
      expect(f1.cells).to eq(1 => [ :open, "red" ], 2 => :gap, 3 => nil, 4 => :fixed, 5 => nil)
      expect([ f1.status, f1.status_version ]).to eq([ :fixed, 4 ])
      expect(f1.text).to eq("f1 v5")

      f2 = row_for("F2")
      expect(f2.cells).to eq(1 => [ :open, "gray" ], 2 => :gap, 3 => :withdrawn, 4 => nil, 5 => [ :open, "red" ])
      expect([ f2.status, f2.status_version ]).to eq([ :open, 5 ])
      expect([ f2.category, f2.color, f2.text ]).to eq([ "bug", "red", "f2 v5" ])

      f3 = row_for("F3")
      expect(f3.cells).to eq(1 => [ :open, "orange" ], 2 => :gap, 3 => [ :open, "orange" ], 4 => [ :open, "orange" ], 5 => [ :open, "orange" ])
      expect([ f3.status, f3.status_version ]).to eq([ :open, 1 ])

      f4 = row_for("F4")
      expect(f4.cells).to eq(1 => nil, 2 => nil, 3 => :fixed, 4 => nil, 5 => nil)
      expect([ f4.status, f4.status_version ]).to eq([ :fixed, 3 ])
    end

    it "orders open rows first, then closed, each by fid" do
      h = thread.history.first
      expect(h.rows.map(&:fid)).to eq(%w[F2 F3 F5 F1 F4])
      expect(h.reviewer).to eq(reviewer)
      expect(h.reviews_by_version).to eq(1 => r1, 3 => r3, 4 => r4, 5 => r5)
    end

    it "builds the card for the latest patchset" do
      card = thread.card
      expect(card.size).to eq(1)
      c = card.first
      expect(c.review).to eq(r5)
      expect(c.newly_fixed).to eq(0)
      expect(c.findings.map { |f| [ f.fid, f.since, f.first_seen ] }).to eq([
        [ nil, nil, nil ], [ "F3", 1, 1 ], [ "F2", 5, 1 ], [ "F5", 5, 5 ]
      ])
      expect(c.findings.first.text).to eq("no fid")
    end

    it "counts fids newly fixed in the card version" do
      r5.destroy!
      expect(thread.summary.mode).to eq(:stale)
      c = thread.card.first
      expect(c.review).to eq(r4)
      expect(c.newly_fixed).to eq(1)
      expect(c.findings.map { |f| [ f.fid, f.since, f.first_seen ] }).to eq([ [ "F3", 1, 1 ] ])
    end

    it "orders reviewers by latest activity" do
      review(2, other_reviewer, at: 1.day.ago)
      expect(thread.history.map { |h| h.reviewer.name }).to eq(%w[Beta Alpha])
      beta = thread.history.first
      expect(beta.rows).to eq([])
      expect(beta.reviews_by_version.keys).to eq([ 2 ])
    end

    it "groups reviews by message and lists them by time" do
      b5 = review(5, other_reviewer)
      expect(thread.by_message[patches[4].id]).to eq([ r5, b5 ])
      expect(thread.by_message[patches[0].id]).to eq([ r1 ])
      expect(thread.reviews).to eq([ r1, r3, r4, r5, b5 ].sort_by(&:reviewed_at))
      expect(thread.card.map(&:review)).to eq([ r5, b5 ])
    end

    it "matches TopicSummaries" do
      expect(thread.summary).to eq(AgenticReviews::TopicSummaries.load([ topic.id ])[topic.id])
    end

    it "keeps gaps after the reviewer's last review while a fid is open" do
      r5.destroy!
      expect(row_for("F3").cells).to include(4 => [ :open, "orange" ], 5 => :gap)
      expect(row_for("F2").cells[5]).to be_nil
      expect(row_for("F1").cells[5]).to be_nil
    end

    it "does not mark a fid withdrawn after it was fixed" do
      review(1, other_reviewer, findings: [ [ "G1", "open", { color: "red" } ] ])
      review(2, other_reviewer, findings: [ [ "G1", "fixed", {} ] ])
      review(3, other_reviewer, findings: [ [ "G1", "withdrawn", {} ] ])
      g1 = thread.history.find { |h| h.reviewer == other_reviewer }.rows.first
      expect(g1.cells).to eq(1 => [ :open, "red" ], 2 => :fixed, 3 => nil, 4 => nil, 5 => nil)
      expect([ g1.status, g1.status_version ]).to eq([ :fixed, 2 ])
    end

    it "drops reviews of messages no longer flagged as patches" do
      patches[0].update_columns(is_patch_submission: false)
      expect(thread.reviews).to eq([ r3, r4, r5 ])
      expect(thread.by_message.keys).to contain_exactly(patches[2].id, patches[3].id, patches[4].id)
      expect(thread.history.first.reviews_by_version.keys).to eq([ 2, 3, 4 ])
    end

    it "skips hidden reviews" do
      r5.update!(hidden_at: Time.current)
      expect(thread.reviews).not_to include(r5)
      expect(thread.history.first.reviews_by_version.keys).to eq([ 1, 3, 4 ])
      expect(row_for("F2").cells[5]).to be_nil
    end
  end

  it "has no card or history without reviews" do
    expect(thread.summary).to be_nil
    expect(thread.card).to be_nil
    expect(thread.history).to eq([])
    expect(thread.by_message).to eq({})
  end
end
