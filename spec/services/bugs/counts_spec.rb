require "rails_helper"

RSpec.describe Bugs::Counts do
  let(:from) { Time.utc(2026, 6, 1) }
  let(:cycle) { FeatureStats::Cycle.new(key: "pg20", label: "PG20", starts_at: from, ends_at: nil) }
  let(:member) { Bugs::Visibility.new(create(:user)) }
  let(:admin) { Bugs::Visibility.new(create(:user, admin: true)) }

  def bug(reported_at: from + 1.day, fixed_at: nil, verdict: "confirmed_bug", triaged: true)
    topic = create(:topic)
    create(:bug_thread, topic: topic, reported_at: reported_at, fixed_at: fixed_at)
    if triaged
      create(:triage_run, topic: topic)
      create(:bug_state, topic: topic, verdict: verdict)
    end
    topic
  end

  def open_ids(visibility, **opts) = described_class.new(visibility, **opts).open.pluck(:topic_id)

  def closed_ids(visibility, **opts) = described_class.new(visibility, **opts).closed.pluck(:topic_id)

  it "counts confirmed unfixed bugs as open, reported in the cycle when given" do
    open = bug
    old = bug(reported_at: from - 5.days)
    bug(verdict: "likely_not_a_bug")
    bug(verdict: "needs_info")
    bug(fixed_at: from + 2.days)
    expect(open_ids(member)).to contain_exactly(open.id, old.id)
    expect(open_ids(member, cycle: cycle)).to eq([ open.id ])
    expect(open_ids(member, topics: [ old.id ])).to eq([ old.id ])
  end

  it "counts fixed threads as closed whatever the verdict, never-triaged ones too" do
    fixed = bug(fixed_at: from + 2.days, verdict: "likely_not_a_bug")
    untriaged = bug(fixed_at: from + 3.days, triaged: false)
    earlier = bug(fixed_at: from - 1.day)
    bug(verdict: "likely_not_a_bug")
    expect(closed_ids(member, cycle: cycle)).to contain_exactly(fixed.id, untriaged.id)
    expect(closed_ids(member)).to contain_exactly(fixed.id, untriaged.id, earlier.id)
  end

  it "hides held and unpublished triage from members only" do
    held = bug
    create(:triage_hold, topic: held)
    held_fixed = bug(fixed_at: from + 2.days)
    create(:triage_hold, topic: held_fixed)
    unpublished = bug(fixed_at: from + 2.days)
    TriageRun.where(topic_id: unpublished.id).update_all(held: "security", released_at: nil)
    expect(open_ids(member)).to be_empty
    expect(closed_ids(member)).to be_empty
    expect(open_ids(admin)).to eq([ held.id ])
    expect(closed_ids(admin)).to contain_exactly(held_fixed.id, unpublished.id)
  end

  it "hides a thread a human classified as a non-bug kind, for admins too" do
    gone = bug
    create(:classification_state, topic: gone, kind: "docs", human: true)
    gone_fixed = bug(fixed_at: from + 2.days)
    create(:classification_state, topic: gone_fixed, kind: "docs", human: true)
    llm = bug
    create(:classification_state, topic: llm, kind: "docs")
    expect(open_ids(admin)).to eq([ llm.id ])
    expect(closed_ids(admin)).to be_empty
  end
end
