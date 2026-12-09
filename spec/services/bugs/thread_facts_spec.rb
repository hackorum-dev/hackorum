require "rails_helper"

RSpec.describe Bugs::ThreadFacts do
  def bug_topic(created_at: 1.month.ago, kind: "bug", not_a_bug: nil)
    topic = create(:topic, created_at: created_at)
    create(:message, topic: topic, sender: topic.creator)
    create(:classification_run, topic: topic, kind: kind, not_a_bug: not_a_bug)
    topic
  end

  let!(:full) do
    bug_topic.tap do |t|
      create(:message, topic: t)
      create(:attachment, :patch_file, message: t.messages.first)
      create(:commitfest_patch_topic, topic: t)
    end
  end
  let!(:committed_at) { 5.days.ago.change(usec: 0) }
  let!(:linked) do
    bug_topic.tap do |t|
      create(:commit_topic, topic: t, commit: create(:commit, committed_at: committed_at))
    end
  end
  let!(:not_bug) { bug_topic(not_a_bug: true) }
  let!(:old_plain) { bug_topic(created_at: Date.new(2022, 1, 1).to_time) }
  let!(:old_state) do
    bug_topic(created_at: Date.new(2022, 1, 1).to_time).tap { |t| create(:bug_state, topic: t) }
  end
  let!(:merged) { bug_topic.tap { |t| t.update_column(:merged_into_topic_id, full.id) } }
  let!(:triaged) do
    bug_topic.tap do |t|
      run = create(:triage_run, topic: t)
      create(:bug_state, topic: t, triage_run: run)
      create(:triage_commit, triage_run: run, topic: t, role: "fix",
             commit: create(:commit, committed_at: 9.days.ago.change(usec: 0)))
      create(:triage_commit, triage_run: run, topic: t, role: "introduced",
             commit: create(:commit, committed_at: 20.days.ago))
    end
  end

  def row(topic) = BugThread.find_by(topic_id: topic.id)

  it "builds rows for bug threads and stated topics" do
    count = described_class.rebuild!
    expect(BugThread.pluck(:topic_id)).to match_array([ full, linked, old_state, triaged ].map(&:id))
    expect(count).to eq(4)
  end

  it "computes flags" do
    described_class.rebuild!
    r = row(full)
    expect([ r.has_replies, r.has_patch, r.in_commitfest, r.fixed_at ]).to eq([ true, true, true, nil ])
    expect(r.reported_at).to be_within(1.second).of(full.created_at)
    r = row(linked)
    expect([ r.has_replies, r.has_patch, r.in_commitfest ]).to eq([ false, false, false ])
    expect(r.fixed_at).to be_within(1.second).of(committed_at)
    expect(row(triaged).fixed_at).to be_within(1.second).of(9.days.ago)
  end

  it "uses the latest done classification" do
    create(:classification_run, topic: full, kind: "bug", not_a_bug: true)
    create(:classification_run, topic: not_bug, status: "failed", kind: "bug")
    described_class.rebuild!
    expect(row(full)).to be_nil
    expect(row(not_bug)).to be_nil
  end

  it "drops rows that left the set" do
    described_class.rebuild!
    ClassificationRun.where(topic_id: full.id).destroy_all
    ClassificationRun.where(topic_id: old_state.id).destroy_all
    described_class.rebuild!
    expect(row(full)).to be_nil
    expect(row(old_state)).to be_present
  end
end
