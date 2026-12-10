require "rails_helper"

RSpec.describe Bugs::Dashboard do
  def board(scope = BugState.all) = described_class.new(scope)

  def facts(state, **attrs)
    create(:bug_thread, topic_id: state.topic_id, **attrs)
    state
  end

  it "works on an empty scope" do
    d = board(BugState.none)
    expect(d.total).to eq(0)
    expect(d.funnel.values).to all(eq(0))
    expect(d.open_by_impact.values.flat_map(&:values)).to all(eq(0))
    expect(d.open_step_totals).to eq("commitfest" => 0, "patch" => 0, "discussed" => 0, "no_reply" => 0)
    expect(d.waiting.map(&:first)).to eq(%w[1m 3m 1y 2y older])
    expect(d.waiting.map(&:last).sum).to eq(0)
    expect(d.verdicts.values.flatten.sum).to eq(0)
    expect(d.versions(all: true)).to eq([])
    expect(d.groups).to eq([])
    expect(d.not_a_bug.values).to eq([ 0, 0, 0, 0 ])
    expect(d.checked).to eq(llm_only: 0, stale: 0, once: 0, two_plus: 0, llm_differs: 0)
    expect(d.clusters).to eq([])
  end

  it "dashboard counts skip held threads" do
    open_bug = seeded(verdict: "confirmed_bug", impact: "high")
    held = seeded(verdict: "confirmed_bug", impact: "high").tap { |s| create(:triage_hold, topic: s.topic) }
    [ open_bug, held ].each { |s| create(:bug_thread, topic_id: s.topic_id, reported_at: 2.days.ago) }
    board = Bugs::Dashboard.new(Bugs::Visibility.new(create(:user)).states)
    expect(board.funnel).to include(confirmed: 1, open_no_reply: 1)
    expect(board.open_by_impact["high"]).to eq("commitfest" => 0, "patch" => 0, "discussed" => 0, "no_reply" => 1)
  end

  it "counts the funnel monotone by furthest step" do
    facts(seeded, fixed_at: 1.day.ago)
    facts(seeded, has_replies: true, has_patch: true)
    facts(seeded, in_commitfest: true)
    facts(seeded, has_replies: true)
    facts(seeded)
    seeded
    facts(seeded(verdict: "needs_info", impact: nil), has_replies: true)
    expect(board.funnel).to eq(confirmed: 6, replied: 4, patch: 3, commitfest: 2, committed: 1, open_no_reply: 2)
  end

  it "splits open confirmed bugs by impact and step" do
    facts(seeded(impact: "high"), has_replies: true, has_patch: true)
    facts(seeded(impact: "high"), in_commitfest: true)
    facts(seeded(impact: "low"), has_replies: true)
    facts(seeded(impact: "low"), fixed_at: 1.day.ago)
    seeded(impact: "medium")
    facts(seeded(verdict: "needs_info", impact: "high"))
    d = board
    expect(d.open_by_impact).to eq(
      "high" => { "commitfest" => 1, "patch" => 1, "discussed" => 0, "no_reply" => 0 },
      "medium" => { "commitfest" => 0, "patch" => 0, "discussed" => 0, "no_reply" => 1 },
      "low" => { "commitfest" => 0, "patch" => 0, "discussed" => 1, "no_reply" => 0 }
    )
    expect(d.open_step_totals).to eq("commitfest" => 1, "patch" => 1, "discussed" => 1, "no_reply" => 1)
  end

  it "adds a no-impact row only when an open bug has no impact" do
    seeded(impact: nil)
    d = board
    expect(d.open_by_impact.keys).to eq([ "high", "medium", "low", "none" ])
    expect(d.open_by_impact["none"]).to eq("commitfest" => 0, "patch" => 0, "discussed" => 0, "no_reply" => 1)
    expect(d.open_step_totals["no_reply"]).to eq(1)
  end

  it "buckets waiting time of open confirmed bugs" do
    facts(seeded, reported_at: 10.days.ago)
    facts(seeded, reported_at: 2.months.ago)
    facts(seeded, reported_at: 18.months.ago)
    facts(seeded, reported_at: 3.years.ago)
    facts(seeded, reported_at: 3.years.ago, fixed_at: 1.year.ago)
    facts(seeded(verdict: "needs_info"), reported_at: 3.years.ago)
    expect(board.waiting).to eq([ [ "1m", 1 ], [ "3m", 1 ], [ "1y", 0 ], [ "2y", 1 ], [ "older", 1 ] ])
  end

  it "counts verdicts with the checked part" do
    seeded
    seeded(human: true, endorsement_count: 1)
    seeded(human: true, endorsement_count: 0)
    seeded(verdict: "needs_info", impact: nil, effect: nil)
    seeded(verdict: "already_fixed", effect: "crash")
    d = board
    expect(d.total).to eq(5)
    expect(d.verdicts).to eq(
      "confirmed_bug" => [ 3, 1 ], "already_fixed" => [ 1, 0 ], "likely_not_a_bug" => [ 0, 0 ],
      "needs_info" => [ 1, 0 ], "multi_report" => [ 0, 0 ]
    )
    expect(d.effects).to include("error" => 3, "crash" => 0)
  end

  it "counts versions of open confirmed bugs by default" do
    facts(seeded(affected_versions: %w[17 16]))
    facts(seeded(affected_versions: %w[17]), fixed_at: 1.day.ago)
    seeded(affected_versions: %w[15])
    seeded(verdict: "needs_info", affected_versions: %w[17 9.6])
    expect(board.versions).to eq([ [ "15", 1 ], [ "16", 1 ], [ "17", 1 ] ])
    expect(board.versions(all: true)).to eq([ [ "9.6", 1 ], [ "15", 1 ], [ "16", 1 ], [ "17", 3 ] ])
  end

  it "counts how much of the triage people checked" do
    seeded
    seeded(human: true, endorsement_count: 1)
    seeded(human: true, endorsement_count: 2, llm_differs: true)
    seeded(human: true, endorsement_count: 3)
    seeded(human: true, endorsement_count: 0)
    expect(board.checked).to eq(llm_only: 1, stale: 1, once: 1, two_plus: 2, llm_differs: 1)
    expect(board.checked.except(:llm_differs).values.sum).to eq(board.total)
  end

  it "counts areas with nil for threads without an area" do
    a = seeded
    b = seeded
    loose = seeded
    seeded
    area = create(:feature_group, area: true)
    child = create(:feature_group, parent: area)
    unparented = create(:feature_group)
    create(:feature_group_topic, feature_group: area, topic: a.topic)
    create(:feature_group_topic, feature_group: child, topic: b.topic)
    create(:feature_group_topic, feature_group: unparented, topic: loose.topic)
    expect(board.groups).to contain_exactly([ area, 2 ], [ nil, 2 ])
  end

  it "resolves merged groups before rolling up" do
    a = seeded
    area = create(:feature_group, area: true)
    old = create(:feature_group, parent: area)
    live = create(:feature_group, parent: area)
    old.update_columns(merged_into_id: live.id)
    create(:feature_group_topic, feature_group: old, topic: a.topic)
    expect(board.groups).to eq([ [ area, 1 ] ])
  end

  it "rolls areas up into categories" do
    a = seeded
    b = seeded
    c = seeded
    seeded
    cat = create(:feature_group, category: true)
    area = create(:feature_group, area: true, parent: cat)
    child = create(:feature_group, parent: area)
    loose_area = create(:feature_group, area: true)
    create(:feature_group_topic, feature_group: area, topic: a.topic)
    create(:feature_group_topic, feature_group: child, topic: b.topic)
    create(:feature_group_topic, feature_group: loose_area, topic: c.topic)
    expect(board.categories).to eq([ [ cat, 2 ], [ nil, 2 ] ])
    expect(board.groups).to contain_exactly([ area, 2 ], [ loose_area, 1 ], [ nil, 1 ])
  end

  it "computes the not_a_bug numbers" do
    seeded(human: true, verdict: "likely_not_a_bug")
    llm_run = create(:triage_run, status: "done", held: nil, verdict: "likely_not_a_bug")
    create(:bug_state, topic: llm_run.topic, triage_run: llm_run, verdict: "likely_not_a_bug")
    both_run = create(:triage_run, status: "done", held: nil, verdict: "likely_not_a_bug")
    create(:bug_state, topic: both_run.topic, triage_run: both_run, verdict: "likely_not_a_bug", human: true)
    overridden_run = create(:triage_run, status: "done", held: nil, verdict: "likely_not_a_bug")
    create(:bug_state, topic: overridden_run.topic, triage_run: overridden_run, human: true)
    seeded
    expect(board.not_a_bug).to eq(llm: 3, human: 2, llm_only: 1, human_only: 1)
  end

  it "clusters same bug links inside the scope" do
    s = Array.new(7) { seeded }
    t = s.map(&:topic_id)
    [ [ 0, 1 ], [ 1, 2 ], [ 3, 4 ] ].each do |i, j|
      pair = [ t[i], t[j] ].sort
      create(:triage_link, topic_id: pair[0], other_topic_id: pair[1])
    end
    pair = [ t[4], t[6] ].sort
    create(:triage_link, topic_id: pair[0], other_topic_id: pair[1], relation: "fix_together")
    outside = create(:topic)
    pair = [ t[5], outside.id ].sort
    create(:triage_link, topic_id: pair[0], other_topic_id: pair[1], evidence: "human")
    expect(board.clusters.map(&:to_set)).to eq([ t.values_at(0, 1, 2).to_set, t.values_at(3, 4).to_set ])
  end

  it "has written-out bucket labels" do
    expect(described_class::WAITING_LABELS.values).to eq([ "under 1 month", "1-3 months", "3-12 months", "1-2 years", "over 2 years" ])
    expect(described_class::FIX_LABELS.values).to eq([ "fix before the report", "under 1 week", "1 week-1 month", "1-3 months", "3-12 months", "over 1 year" ])
  end
end
