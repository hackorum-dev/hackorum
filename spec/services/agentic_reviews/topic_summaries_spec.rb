require "rails_helper"

RSpec.describe AgenticReviews::TopicSummaries do
  let(:topic) { create(:topic) }
  let(:reviewer_a) { create(:agentic_reviewer, name: "Alpha") }
  let(:reviewer_b) { create(:agentic_reviewer, name: "Beta") }

  def patch(t = topic, at: nil)
    at ||= (t.messages.maximum(:created_at) || 10.days.ago) + 1.hour
    create(:message, topic: t, is_patch_submission: true, created_at: at)
  end

  def row(category, count, color)
    { "category" => category, "count" => count, "color" => color }
  end

  def review(message, reviewer = reviewer_a, counts: [], verdict_color: nil, **attrs)
    r = build(:agentic_review, message: message, agentic_reviewer: reviewer, counts: counts,
                               verdict_color: verdict_color, **attrs)
    r.color = r.compute_color
    r.save!
    r
  end

  def summary(t = topic)
    described_class.load([ t.id ])[t.id]
  end

  it "uses the latest patchset when it has reviews" do
    v1 = patch
    v2 = patch
    review(v1, reviewer_a, counts: [ row("bug", 9, "red") ])
    review(v2, reviewer_a, counts: [ row("bug", 3, "red"), row("likely_bug", 1, "orange") ], verdict: "Needs work", verdict_color: "orange")
    review(v2, reviewer_b, counts: [ row("bug", 2, "red") ])

    s = summary
    expect(s.mode).to eq(:latest)
    expect(s.color).to eq("red")
    expect(s.badge).to eq(5)
    expect(s.version).to eq(2)
    expect(s.latest_version).to eq(2)
    expect(s.message_id).to eq(v2.id)
    expect(s.latest_message_id).to eq(v2.id)
    expect(s.lines.map(&:reviewer_name)).to eq(%w[Alpha Beta])
    line = s.lines.first
    expect(line.verdict).to eq("Needs work")
    expect(line.verdict_color).to eq("orange")
    expect(line.color).to eq("red")
    expect(line.counts).to eq([ row("bug", 3, "red"), row("likely_bug", 1, "orange") ])
    expect(line.url).to be_present
    expect(line.owner_name).to eq("User ##{reviewer_a.user_id}")
  end

  it "names the owner by primary alias, then username" do
    create(:alias, person: reviewer_a.user.person, name: "Jane Doe")
    reviewer_b.user.update_columns(username: "bob")
    v1 = patch
    review(v1, reviewer_a)
    review(v1, reviewer_b)
    expect(summary.lines.map(&:owner_name)).to eq([ "Jane Doe", "bob" ])
  end

  it "falls back to the most recent reviewed patchset" do
    v1 = patch
    patch
    review(v1, counts: [ row("likely_bug", 2, "orange") ])

    s = summary
    expect(s.mode).to eq(:stale)
    expect(s.version).to eq(1)
    expect(s.message_id).to eq(v1.id)
    expect(s.latest_version).to eq(2)
    expect(s.color).to eq("orange")
    expect(s.badge).to eq(2)
  end

  it "flips to stale when a new patchset arrives, with no review write" do
    v1 = patch
    review(v1)
    expect(summary.mode).to eq(:latest)

    v2 = patch
    s = summary
    expect(s.mode).to eq(:stale)
    expect(s.version).to eq(1)
    expect(s.latest_version).to eq(2)
    expect(s.latest_message_id).to eq(v2.id)
  end

  it "shows ! when the worst color comes only from the verdict" do
    review(patch, verdict: "Mechanism doubt", verdict_color: "red", counts: [ row("nit", 3, "gray") ])
    s = summary
    expect(s.color).to eq("red")
    expect(s.badge).to eq("!")
  end

  it "has no badge for a clean review" do
    review(patch, counts: [ row("bug", 0, "red") ])
    s = summary
    expect(s.color).to eq("green")
    expect(s.badge).to be_nil
  end

  it "counts gray findings when gray is worst" do
    review(patch, counts: [ row("nit", 4, "gray") ])
    s = summary
    expect(s.color).to eq("gray")
    expect(s.badge).to eq(4)
  end

  it "ignores hidden reviews" do
    v1 = patch
    v2 = patch
    review(v1, counts: [ row("nit", 1, "gray") ])
    review(v2, counts: [ row("bug", 1, "red") ], hidden_at: Time.current)

    s = summary
    expect(s.mode).to eq(:stale)
    expect(s.version).to eq(1)
    expect(s.color).to eq("gray")
  end

  it "is absent when all reviews are hidden" do
    review(patch, hidden_at: Time.current)
    expect(described_class.load([ topic.id ])).to eq({})
  end

  it "ignores reviews of disabled reviewers" do
    v1 = patch
    review(v1, reviewer_a, counts: [ row("bug", 1, "red") ])
    review(v1, reviewer_b, counts: [ row("nit", 1, "gray") ])
    reviewer_a.update!(disabled_at: Time.current)

    s = summary
    expect(s.lines.map(&:reviewer_name)).to eq([ "Beta" ])
    expect(s.color).to eq("gray")
  end

  it "ignores reviews whose owner is not active" do
    review(patch)
    reviewer_a.user.update!(deleted_at: Time.current)
    expect(described_class.load([ topic.id ])).to eq({})
  end

  it "follows a message moved to another topic" do
    other = create(:topic)
    v1 = patch
    review(v1, counts: [ row("bug", 1, "red") ])
    v1.update_columns(topic_id: other.id)

    result = described_class.load([ topic.id, other.id ])
    expect(result.keys).to eq([ other.id ])
    expect(result[other.id].message_id).to eq(v1.id)
  end

  it "loads several topics in two queries" do
    other = create(:topic)
    review(patch, reviewer_a, counts: [ row("bug", 1, "red") ])
    review(patch(other), reviewer_b, counts: [ row("nit", 1, "gray") ])

    queries = []
    callback = ->(*, payload) { queries << payload[:sql] unless payload[:name] == "SCHEMA" || payload[:cached] }
    result = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      r = described_class.load([ topic.id, other.id ])
      r.values.flat_map(&:lines).map(&:owner_name)
      r
    end
    expect(result.keys).to contain_exactly(topic.id, other.id)
    expect(queries.size).to eq(2)
  end

  it "returns {} for no topics" do
    expect(described_class.load([])).to eq({})
  end
end
