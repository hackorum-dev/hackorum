require "rails_helper"

RSpec.describe Bugs::Filter do
  let(:states) { BugState.all }

  def facts(state, **attrs)
    create(:bug_thread, topic_id: state.topic_id, **attrs)
    state
  end

  def link(a, b, **attrs)
    low, high = [ a.topic_id, b.topic_id ].sort
    create(:triage_link, topic_id: low, other_topic_id: high, **attrs)
  end

  it "ignores unknown and malformed values" do
    filter = described_class.new(ActionController::Parameters.new(
      verdict: "nope", impact: [ "bad" ], group: { a: 1 }, effect: { a: "crash" }, other: "1", thread: "x",
      closure: "x", step: "x", waiting: "x", relation: "x"
    ))
    expect(filter.to_h).to eq({})
    expect(filter.apply(states).to_sql).to eq(states.to_sql)
  end

  it "keeps active keys in with and drops nil" do
    filter = described_class.new({ verdict: "confirmed_bug", "impact" => "low", bogus: "1" })
    expect(filter.to_h).to eq({ "verdict" => "confirmed_bug", "impact" => "low" })
    expect(filter.with("effect" => "crash")).to eq({ "verdict" => "confirmed_bug", "impact" => "low", "effect" => "crash" })
    expect(filter.with(impact: nil)).to eq({ "verdict" => "confirmed_bug" })
  end

  it "filters by verdict, impact, effect, version" do
    a = seeded(verdict: "confirmed_bug", impact: "high", effect: "crash", affected_versions: %w[16 17])
    b = seeded(verdict: "needs_info", impact: nil, effect: nil, affected_versions: %w[15])
    expect(described_class.new(verdict: "needs_info").apply(states)).to contain_exactly(b)
    expect(described_class.new(impact: "high", effect: "crash").apply(states)).to contain_exactly(a)
    expect(described_class.new(impact: "none").apply(states)).to contain_exactly(b)
    expect(described_class.new(version: "16").apply(states)).to contain_exactly(a)
  end

  it "takes several values for multi keys, any of them matches" do
    a = seeded(verdict: "confirmed_bug", impact: "high", affected_versions: %w[16 17])
    b = seeded(verdict: "needs_info", impact: nil, effect: nil, affected_versions: %w[15])
    c = seeded(verdict: "already_fixed", impact: nil, effect: nil, affected_versions: [])
    filter = described_class.new(ActionController::Parameters.new(verdict: %w[needs_info confirmed_bug needs_info nope]))
    expect(filter.to_h).to eq({ "verdict" => %w[needs_info confirmed_bug] })
    expect(filter.selected?("verdict", "needs_info")).to be(true)
    expect(filter.selected?("verdict", "already_fixed")).to be(false)
    expect(filter.apply(states)).to contain_exactly(a, b)
    expect(described_class.new(verdict: [ "needs_info" ]).to_h).to eq({ "verdict" => "needs_info" })
    expect(described_class.new(impact: %w[high none]).apply(states)).to contain_exactly(a, b, c)
    expect(described_class.new(version: %w[15 17]).apply(states)).to contain_exactly(a, b)
    expect(described_class.new(group: %w[a b]).to_h).to eq({})
  end

  it "filters group by area slug, child slug or none" do
    on_area = seeded
    on_child = seeded
    loose = seeded
    ungrouped = seeded
    area = create(:feature_group, area: true)
    child = create(:feature_group, parent: area)
    unparented = create(:feature_group)
    create(:feature_group_topic, feature_group: area, topic: on_area.topic)
    create(:feature_group_topic, feature_group: child, topic: on_child.topic)
    create(:feature_group_topic, feature_group: unparented, topic: loose.topic)
    create(:feature_group_topic, feature_group: nil, topic: ungrouped.topic)
    expect(described_class.new(group: area.slug).apply(states)).to contain_exactly(on_area, on_child)
    expect(described_class.new(group: child.slug).apply(states)).to contain_exactly(on_child)
    expect(described_class.new(group: unparented.slug).apply(states)).to contain_exactly(loose)
    expect(described_class.new(group: "none").apply(states)).to contain_exactly(loose, ungrouped)
  end

  it "filters group by category slug over its areas and their children" do
    on_area = seeded
    on_child = seeded
    elsewhere = seeded
    cat = create(:feature_group, category: true)
    area = create(:feature_group, area: true, parent: cat)
    child = create(:feature_group, parent: area)
    create(:feature_group_topic, feature_group: area, topic: on_area.topic)
    create(:feature_group_topic, feature_group: child, topic: on_child.topic)
    create(:feature_group_topic, feature_group: create(:feature_group, area: true), topic: elsewhere.topic)
    expect(described_class.new(group: cat.slug).apply(states)).to contain_exactly(on_area, on_child)
  end

  it "filters review states and llm_differs" do
    fresh = seeded
    stale = seeded(human: true, endorsement_count: 0)
    checked = seeded(human: true, endorsement_count: 1, llm_differs: true)
    expect(described_class.new(review: "stale").apply(states)).to contain_exactly(stale)
    expect(described_class.new(review: "unreviewed").apply(states)).to contain_exactly(fresh)
    expect(described_class.new(llm_differs: "1").apply(states)).to contain_exactly(checked)
    expect(described_class.new(review: %w[once stale]).apply(states)).to contain_exactly(stale, checked)
  end

  it "filters not_a_bug with the dashboard definitions" do
    human = seeded(human: true, verdict: "likely_not_a_bug")
    expect(described_class.new(not_a_bug: "human_only").apply(states)).to contain_exactly(human)
    expect(described_class.new(not_a_bug: "llm").apply(states)).to be_empty
  end

  it "filters by thread facts, missing facts count as no" do
    replied = facts(seeded, has_replies: true)
    patched = facts(seeded, has_patch: true)
    cf = facts(seeded, in_commitfest: true)
    bare = facts(seeded)
    none = seeded
    expect(described_class.new(thread: "replies").apply(states)).to contain_exactly(replied)
    expect(described_class.new(thread: "no_replies").apply(states)).to contain_exactly(patched, cf, bare, none)
    expect(described_class.new(thread: "patch").apply(states)).to contain_exactly(patched)
    expect(described_class.new(thread: "no_patch").apply(states)).to contain_exactly(replied, cf, bare, none)
    expect(described_class.new(thread: "commitfest").apply(states)).to contain_exactly(cf)
  end

  it "filters by closure and step" do
    fixed = facts(seeded, fixed_at: 1.day.ago, has_replies: true)
    closed = seeded(verdict: "already_fixed")
    Bugs::Log.record!(topic_id: closed.topic_id, kind: "agree", user: create(:user))
    likely = facts(seeded(verdict: "likely_not_a_bug"), has_patch: true)
    open = facts(seeded, in_commitfest: true)
    bare = seeded(verdict: "needs_info")
    expect(described_class.new(closure: "fixed").apply(states)).to contain_exactly(fixed)
    expect(described_class.new(closure: "closed").apply(states)).to contain_exactly(closed)
    expect(described_class.new(closure: "likely_closed").apply(states)).to contain_exactly(likely)
    expect(described_class.new(closure: "open").apply(states)).to contain_exactly(open, bare)
    expect(described_class.new(step: "fixed").apply(states)).to contain_exactly(fixed)
    expect(described_class.new(step: "commitfest").apply(states)).to contain_exactly(open)
    expect(described_class.new(step: "patch").apply(states)).to contain_exactly(likely)
    expect(described_class.new(step: "no_reply").apply(states)).to contain_exactly(closed, bare)
    expect(described_class.new(closure: %w[fixed closed]).apply(states)).to contain_exactly(fixed, closed)
    expect(described_class.new(step: %w[commitfest patch]).apply(states)).to contain_exactly(open, likely)
  end

  it "filters waiting time of open threads" do
    young = facts(seeded, reported_at: 10.days.ago)
    old = facts(seeded, reported_at: 3.years.ago)
    facts(seeded, reported_at: 10.days.ago, fixed_at: 1.day.ago)
    expect(described_class.new(waiting: "1m").apply(states)).to contain_exactly(young)
    expect(described_class.new(waiting: "older").apply(states)).to contain_exactly(old)
    expect(described_class.new(waiting: %w[1m older]).apply(states)).to contain_exactly(young, old)
    expect(described_class.new(fix_time: "1w").to_h).to eq({})
  end

  it "filters by link evidence and relation inside the scope" do
    a = seeded
    b = seeded
    c = seeded
    d = seeded
    link(a, b, evidence: "human")
    link(c, d, relation: "fix_together")
    expect(described_class.new(evidence: "human").apply(states)).to contain_exactly(a, b)
    expect(described_class.new(evidence: "same_fix").apply(states)).to be_empty
    expect(described_class.new(relation: "same_bug").apply(states)).to contain_exactly(a, b)
    expect(described_class.new(relation: "fix_together").apply(states)).to contain_exactly(c, d)
  end

  it "counts evidence and relation only when both ends are in the scope" do
    a = seeded
    b = seeded
    create(:triage_hold, topic: b.topic)
    link(a, b, evidence: "human")
    member = Bugs::Visibility.new(nil).states
    admin = Bugs::Visibility.new(create(:user, admin: true)).states
    expect(described_class.new(evidence: "human").apply(member)).to be_empty
    expect(described_class.new(relation: "same_bug").apply(member)).to be_empty
    expect(described_class.new(evidence: "human").apply(admin)).to contain_exactly(a, b)
    expect(described_class.new(relation: "same_bug").apply(admin)).to contain_exactly(a, b)
  end

  it "keeps all in to_h and with without filtering" do
    filter = described_class.new(all: "1", verdict: "confirmed_bug")
    expect(filter.to_h).to eq({ "all" => "1", "verdict" => "confirmed_bug" })
    expect(filter.with(impact: "low")).to include("all" => "1")
    expect(filter.with(all: nil)).to eq({ "verdict" => "confirmed_bug" })
    expect(described_class.new(all: "1").apply(states).to_sql).to eq(states.to_sql)
  end

  it "combines with the dashboard" do
    facts(seeded, has_replies: true)
    facts(seeded)
    scope = described_class.new(thread: "replies", closure: "open", step: "discussed").apply(states)
    board = Bugs::Dashboard.new(scope)
    expect(board.total).to eq(1)
    expect(board.funnel).to include(confirmed: 1, replied: 1)
  end

  describe "cycles" do
    let(:from) { Time.utc(2026, 6, 1) }

    before { create(:release_tag, name: "REL_19_BETA1", released_at: from) }

    def bug(**thread)
      state = create(:bug_state)
      facts(state, **thread).topic_id
    end

    it "limits reported and fixed to the cycle, ignoring unknown keys", :aggregate_failures do
      reported = bug(reported_at: from + 1.day)
      bug(reported_at: from - 1.day)
      fixed = bug(reported_at: from - 5.days, fixed_at: from + 1.day)
      bug(reported_at: from - 50.days, fixed_at: from - 1.day)
      expect(described_class.new("reported" => "pg20").apply(states).pluck(:topic_id)).to eq([ reported ])
      expect(described_class.new("fixed" => "pg20").apply(states).pluck(:topic_id)).to eq([ fixed ])
      expect(described_class.new("fixed" => "nope").to_h).to eq({})
    end
  end
end
