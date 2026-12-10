require "rails_helper"

RSpec.describe Bugs::Closure do
  def facts(**attrs)
    topic = create(:topic)
    create(:bug_thread, topic: topic, **attrs)
  end

  def row(topic_id)
    rel = described_class.join(BugState.where(topic_id: topic_id))
    rel.pick(Arel.sql(described_class.state_sql), Arel.sql(described_class.step_sql),
             Arel.sql(described_class.confirmed_at_sql))
  end

  def bare(bt)
    BugThread.from("bug_threads bt").joins("LEFT JOIN bug_states ON bug_states.topic_id = bt.topic_id")
      .where("bt.id = ?", bt.id).pick(Arel.sql(described_class.state_sql), Arel.sql(described_class.step_sql))
  end

  it "says fixed when there is a fix commit" do
    bt = facts(fixed_at: 2.days.ago)
    create(:bug_state, topic_id: bt.topic_id, verdict: "likely_not_a_bug", endorsement_count: 1)
    expect(row(bt.topic_id).first(2)).to eq(%w[fixed fixed])
  end

  it "says fixed for a never-triaged thread with a fix" do
    expect(bare(facts(fixed_at: 2.days.ago, has_replies: true))).to eq(%w[fixed fixed])
    expect(bare(facts(has_patch: true))).to eq(%w[open patch])
  end

  it "says likely_closed for unendorsed already_fixed without commit" do
    bt = facts(has_replies: true)
    create(:bug_state, topic_id: bt.topic_id, verdict: "already_fixed")
    expect(row(bt.topic_id)).to eq([ "likely_closed", "discussed", nil ])
  end

  it "says closed once endorsed, confirmed at the agree time" do
    bt = facts
    create(:bug_state, topic_id: bt.topic_id, verdict: "already_fixed", human: true)
    create(:wiki_edit, topic_id: bt.topic_id, kind: "llm_rerun", user: nil, created_at: Time.zone.local(2024, 1, 2))
    agree = create(:wiki_edit, topic_id: bt.topic_id, kind: "agree", created_at: Time.zone.local(2024, 1, 5))
    create(:wiki_edit, topic_id: bt.topic_id, kind: "agree", created_at: Time.zone.local(2024, 2, 5))
    state_name, step, confirmed = row(bt.topic_id)
    expect([ state_name, step ]).to eq(%w[closed no_reply])
    expect(confirmed).to eq(agree.created_at)
  end

  it "ignores classification agree and edit rows" do
    bt = facts
    create(:bug_state, topic_id: bt.topic_id, verdict: "already_fixed", human: true)
    create(:wiki_edit, domain: "classification", topic_id: bt.topic_id, kind: "agree")
    create(:wiki_edit, domain: "classification", topic_id: bt.topic_id, kind: "edit")
    expect(row(bt.topic_id).last).to be_nil
  end

  it "only counts endorsements since the last verdict change" do
    bt = facts
    create(:bug_state, topic_id: bt.topic_id, verdict: "already_fixed", human: true)
    create(:wiki_edit, topic_id: bt.topic_id, kind: "agree", created_at: Time.zone.local(2023, 12, 1))
    change = create(:wiki_edit, topic_id: bt.topic_id, kind: "edit", diff: { "verdict" => %w[likely_not_a_bug already_fixed] },
                               created_at: Time.zone.local(2024, 1, 1))
    create(:wiki_edit, topic_id: bt.topic_id, kind: "edit", diff: { "impact" => %w[low high] }, created_at: Time.zone.local(2024, 1, 3))
    expect(row(bt.topic_id)).to eq([ "closed", "no_reply", change.created_at ])
  end

  it "closed survives a mirror link row from another thread" do
    bt = facts
    state = create(:bug_state, topic_id: bt.topic_id, verdict: "likely_not_a_bug")
    agree = Bugs::Log.record!(topic_id: bt.topic_id, kind: "agree", user: create(:user))
    travel 1.day do
      Bugs::Log.record!(topic_id: bt.topic_id, kind: "link_add", user: create(:user), endorses: false, diff: { "other_topic_id" => 1 })
      Bugs::Log.record!(topic_id: bt.topic_id, kind: "link_relation", user: create(:user), endorses: false,
                        diff: { "other_topic_id" => 1, "relation" => %w[same_bug fix_together] })
    end
    expect(state.reload.endorsement_count).to eq(0)
    expect(row(bt.topic_id)).to eq([ "closed", "no_reply", agree.created_at ])
  end

  it "closed is lost when the verdict changes, a verdict edit back confirms it" do
    bt = facts
    state = create(:bug_state, topic_id: bt.topic_id, verdict: "likely_not_a_bug")
    Bugs::Log.record!(topic_id: bt.topic_id, kind: "agree", user: create(:user))
    expect(row(bt.topic_id).first).to eq("closed")

    travel 1.day do
      state.reload.update!(verdict: "confirmed_bug")
      Bugs::Log.record!(topic_id: bt.topic_id, kind: "edit", user: create(:user), diff: { "verdict" => %w[likely_not_a_bug confirmed_bug] })
    end
    expect(row(bt.topic_id).first).to eq("open")

    state.reload.update!(verdict: "likely_not_a_bug")
    expect(row(bt.topic_id)).to eq([ "closed", "no_reply", WikiEdit.where(kind: "edit").sole.created_at ])
    WikiEdit.where(kind: "edit").update_all(user_id: nil)
    expect(row(bt.topic_id)).to eq([ "likely_closed", "no_reply", nil ])

    back = travel(2.days) do
      Bugs::Log.record!(topic_id: bt.topic_id, kind: "edit", user: create(:user), diff: { "verdict" => %w[confirmed_bug likely_not_a_bug] })
    end
    expect(row(bt.topic_id)).to eq([ "closed", "no_reply", back.created_at ])
  end

  it "says open for other verdicts without fix" do
    bt = facts(in_commitfest: true)
    create(:bug_state, topic_id: bt.topic_id, verdict: "needs_info", endorsement_count: 2)
    expect(row(bt.topic_id).first(2)).to eq(%w[open commitfest])
  end

  it "keeps the step ladder order" do
    expect(described_class::STATES).to eq(%w[fixed closed likely_closed open])
    expect(described_class::STEPS).to eq(%w[fixed commitfest patch discussed no_reply])
    bt = facts(has_replies: true, has_patch: true)
    create(:bug_state, topic_id: bt.topic_id)
    expect(row(bt.topic_id)[1]).to eq("patch")
  end
end
