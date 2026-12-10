require "rails_helper"

RSpec.describe FeatureStats::Facts do
  let(:from) { Time.utc(2026, 6, 1) }
  let(:cycle) { FeatureStats::Cycle.new(key: "pg20", label: "PG20", starts_at: from, ends_at: nil) }
  let(:committer) { create(:person).tap { |p| ContributorMembership.create!(person: p, contributor_type: "committer") } }
  let(:committer_alias) { create(:alias, person: committer) }
  let(:topic) { create(:topic, created_at: from + 1.day) }

  def msg(t, at, **attrs) = create(:message, { topic: t, created_at: at }.merge(attrs))
  def row(t = topic) = FeatureThreadCycle.find_by(cycle: "pg20", topic_id: t.id)

  it "counts messages people and committer messages in the cycle only" do
    msg(topic, from - 2.days)
    a = msg(topic, from + 2.days)
    msg(topic, from + 3.days, sender: a.sender)
    msg(topic, from + 4.days, sender: committer_alias)
    expect(described_class.rebuild!(cycle)).to eq(1)
    expect(row).to have_attributes(messages: 3, people: 2, committer_messages: 1,
                                   first_message_at: from + 2.days, last_message_at: from + 4.days)
    expect(FeatureThreadCyclePerson.where(topic_id: topic.id, cycle: "pg20").pluck(:messages, :committer))
      .to match_array([ [ 2, false ], [ 1, true ] ])
  end

  it "skips merged topics and topics without cycle messages" do
    old = create(:topic)
    msg(old, from - 1.day)
    merged = create(:topic)
    msg(merged, from + 1.day)
    merged.update_column(:merged_into_topic_id, topic.id)
    msg(topic, from + 1.day)
    described_class.rebuild!(cycle)
    expect(FeatureThreadCycle.pluck(:topic_id)).to eq([ topic.id ])
  end

  it "patch messages and commits exclude back-patch copies" do
    msg(topic, from + 2.days, is_patch_submission: true)
    msg(topic, from + 2.days, is_patch_submission: true)
    msg(topic, from + 3.days)
    msg(topic, from - 3.days, is_patch_submission: true)
    create(:commit_topic, topic: topic, commit: create(:commit, committed_at: from + 5.days))
    create(:commit_topic, topic: topic, commit: create(:commit, committed_at: from + 5.days, cherry_picked_from_sha: "abc"))
    create(:commit_topic, topic: topic, commit: create(:commit, committed_at: from - 5.days))
    described_class.rebuild!(cycle)
    expect(row).to have_attributes(patch_messages: 2, commits: 1)
  end

  it "started_in_cycle" do
    old = create(:topic, created_at: from - 10.days)
    msg(old, from + 1.day)
    msg(topic, from + 1.day)
    described_class.rebuild!(cycle)
    expect(row.started_in_cycle).to be(true)
    expect(row(old).started_in_cycle).to be(false)
  end

  it "latest commitfest status" do
    msg(topic, from + 1.day)
    patch = create(:commitfest_patch)
    create(:commitfest_patch_topic, topic: topic, commitfest_patch: patch)
    create(:commitfest_patch_commitfest, commitfest_patch: patch, status: "Needs review",
           commitfest: create(:commitfest, start_date: Date.new(2026, 1, 1)))
    create(:commitfest_patch_commitfest, commitfest_patch: patch, status: "Committed",
           commitfest: create(:commitfest, start_date: Date.new(2026, 7, 1)))
    described_class.rebuild!(cycle)
    expect(row.commitfest_status).to eq("Committed")
  end

  it "rebuild replaces old rows" do
    msg(topic, from + 1.day)
    described_class.rebuild!(cycle)
    msg(topic, from + 2.days)
    FeatureThreadCycle.create!(topic: create(:topic), cycle: "pg20", refreshed_at: Time.current)
    other = FeatureThreadCycle.create!(topic: topic, cycle: "last90", refreshed_at: Time.current)
    expect(described_class.rebuild!(cycle)).to eq(1)
    expect(row.messages).to eq(2)
    expect(FeatureThreadCyclePerson.where(cycle: "pg20").sum(:messages)).to eq(2)
    expect(FeatureThreadCycle.exists?(other.id)).to be(true)
  end
end
