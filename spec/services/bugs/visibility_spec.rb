require "rails_helper"

RSpec.describe Bugs::Visibility do
  it "hides held threads from non-admins, including link diffs" do
    open_state = seeded
    held_state = seeded.tap { |s| create(:triage_hold, topic: s.topic) }
    Bugs::Log.record!(topic_id: open_state.topic_id, kind: "llm_link", diff: { "other_topic_id" => held_state.topic_id, "evidence" => "judged" })
    vis = described_class.new(create(:user))
    expect(vis.states.pluck(:topic_id)).to eq([ open_state.topic_id ])
    expect(vis.edits).to be_empty
    expect(described_class.new(create(:user, admin: true)).states.count).to eq(2)
  end

  it "lists a state unless a human classified it as a non-bug kind" do
    kept = seeded
    hidden = seeded
    llm = seeded
    flagged = seeded
    create(:classification_state, topic: hidden.topic, kind: "docs", human: true)
    create(:classification_state, topic: llm.topic, kind: "docs")
    create(:classification_state, topic: flagged.topic, kind: "bug", not_a_bug: true, human: true)
    expected = [ kept, llm, flagged ].map(&:topic_id)
    expect(described_class.new(create(:user)).states.pluck(:topic_id)).to match_array(expected)
    expect(described_class.new(create(:user, admin: true)).states.pluck(:topic_id)).to match_array(expected)
  end

  it "keeps link rows naming visible threads" do
    a = seeded
    b = seeded
    Bugs::Log.record!(topic_id: a.topic_id, kind: "llm_link", diff: { "other_topic_id" => b.topic_id, "evidence" => "judged" })
    Bugs::Log.record!(topic_id: a.topic_id, kind: "agree", user: create(:user))
    expect(described_class.new(create(:user)).edits.count).to eq(2)
  end

  it "does not show a thread whose only run is held and unreleased" do
    run = create(:triage_run, held: "security")
    create(:bug_state, topic: run.topic, triage_run: run)
    vis = described_class.new(create(:user))
    expect(vis.states).to be_empty
    expect(vis.visible?(run.topic_id)).to be(false)
  end

  it "shows everything to admins and answers visible?" do
    state = seeded
    expect(described_class.new(create(:user)).visible?(state.topic_id)).to be(true)
    expect(described_class.new(nil).visible?(state.topic_id)).to be(true)
    expect(described_class.new(nil).admin?).to be(false)
  end

  it "answers topic_visible? with a single check" do
    open_state = seeded
    held_state = seeded.tap { |s| create(:triage_hold, topic: s.topic) }
    unpublished = create(:triage_run, held: "security")
    member = described_class.new(create(:user))
    expect(member.topic_visible?(open_state.topic_id)).to be(true)
    expect(member.topic_visible?(held_state.topic_id)).to be(false)
    expect(member.topic_visible?(unpublished.topic_id)).to be(false)
    expect(member.topic_visible?(nil)).to be(false)
    expect(described_class.new(create(:user, admin: true)).topic_visible?(held_state.topic_id)).to be(true)
  end
end
