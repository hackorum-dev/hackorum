require "rails_helper"

RSpec.describe Bugs::TopicMerge do
  let(:source) { create(:topic) }
  let(:target) { create(:topic) }
  let(:alice) { create(:user) }

  def merge
    described_class.call(source: source, target: target)
  end

  it "moves the source state when the target has none" do
    state = create(:bug_state, topic: source, verdict: "needs_info")
    merge
    expect(state.reload.topic_id).to eq(target.id)
    expect(BugState.where(topic_id: source.id)).to be_empty
  end

  it "keeps a human target" do
    create(:bug_state, topic: source, human: true, verdict: "needs_info", impact: nil, effect: nil)
    kept = create(:bug_state, topic: target, human: true, verdict: "confirmed_bug")
    merge
    expect(BugState.where(topic_id: source.id)).to be_empty
    expect(kept.reload.verdict).to eq("confirmed_bug")
  end

  it "copies a human source over an unreviewed target" do
    create(:bug_state, topic: source, human: true, verdict: "already_fixed", impact: nil, effect: nil, affected_versions: [ "16" ])
    kept = create(:bug_state, topic: target, human: false)
    merge
    expect(BugState.where(topic_id: source.id)).to be_empty
    expect(kept.reload).to have_attributes(verdict: "already_fixed", impact: nil, affected_versions: [ "16" ], human: true)
  end

  it "keeps an unreviewed target against an unreviewed source" do
    create(:bug_state, topic: source, verdict: "needs_info", impact: nil, effect: nil)
    kept = create(:bug_state, topic: target)
    merge
    expect(kept.reload.verdict).to eq("confirmed_bug")
    expect(BugState.where(topic_id: source.id)).to be_empty
  end

  it "moves edits even without a source state" do
    edit = create(:wiki_edit, topic: source, user: alice, kind: "agree")
    kept = create(:bug_state, topic: target)
    merge
    expect(edit.reload.topic_id).to eq(target.id)
    expect(kept.reload.endorsement_count).to eq(0)
  end

  it "writes the note again only for values of a person" do
    create(:bug_state, topic: source, human: true, verdict: "already_fixed", impact: nil, effect: nil)
    create(:bug_state, topic: target)
    expect(Bugs::BotTags).to receive(:sync!).with(have_attributes(topic_id: target.id, verdict: "already_fixed"))
    merge

    untouched = create(:bug_state)
    described_class.call(source: untouched.topic, target: create(:topic))
  end

  it "bumps edited_at so moved agreements stop counting" do
    state = create(:bug_state, topic: source, human: true, endorsement_count: 1)
    create(:wiki_edit, topic: source, user: alice, kind: "agree", created_at: 1.hour.ago)
    Bugs::Log.recount!(state)
    expect(state.reload.endorsement_count).to eq(1)
    merge
    expect(state.reload).to have_attributes(topic_id: target.id, endorsement_count: 0)
    expect(state.edited_at).to be_present
    expect(WikiEdit.where(topic_id: target.id, kind: "agree").count).to eq(1)
  end

  it "points the target at its current run" do
    run = create(:triage_run, topic: target)
    create(:bug_state, topic: source, triage_run: nil)
    merge
    expect(BugState.find_by(topic_id: target.id).triage_run_id).to eq(run.id)
  end

  it "leaves a seeded target alone when nothing moved" do
    state = create(:bug_state, topic: target, human: true)
    create(:wiki_edit, topic: target, user: alice, kind: "agree", created_at: 1.hour.ago)
    Bugs::Log.recount!(state)
    before = state.reload.slice(:endorsement_count, :edited_at)
    merge
    expect(state.reload.slice(:endorsement_count, :edited_at)).to eq(before)
    expect(state.endorsement_count).to eq(1)
  end
end
