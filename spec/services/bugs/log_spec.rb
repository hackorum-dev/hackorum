require "rails_helper"

RSpec.describe Bugs::Log do
  it "counts an agreement until somebody changes the bug" do
    state = create(:bug_state)
    alice, bob = create_list(:user, 2)
    described_class.record!(topic_id: state.topic_id, kind: "agree", user: alice)
    expect(state.reload).to have_attributes(human: true, endorsement_count: 1)
    described_class.record!(topic_id: state.topic_id, kind: "edit", user: bob, diff: { "impact" => %w[low high] })
    expect(state.reload.endorsement_count).to eq(1)
    expect(state.review_state).to eq("once")
  end

  it "does nothing for a thread without a state" do
    expect(described_class.record!(topic_id: create(:topic).id, kind: "agree", user: create(:user))).to be_nil
    expect(WikiEdit.count).to eq(0)
  end

  it "lets system rows leave the review alone" do
    state = create(:bug_state)
    described_class.record!(topic_id: state.topic_id, kind: "agree", user: create(:user))
    described_class.record!(topic_id: state.topic_id, kind: "llm_link", diff: { "other_topic_id" => 1, "evidence" => "same_fix" })
    expect(state.reload).to have_attributes(endorsement_count: 1, edited_at: nil)
  end

  it "lets a mirror row make the review stale without endorsing" do
    state = create(:bug_state)
    described_class.record!(topic_id: state.topic_id, kind: "agree", user: create(:user))
    described_class.record!(topic_id: state.topic_id, kind: "link_add", user: create(:user), diff: { "other_topic_id" => 1 }, endorses: false)
    expect(state.reload).to have_attributes(endorsement_count: 0, human: true)
    expect(state.review_state).to eq("stale")
  end

  it "counts a user once and bumps lock_version" do
    state = create(:bug_state)
    alice = create(:user)
    2.times { described_class.record!(topic_id: state.topic_id, kind: "agree", user: alice) }
    state.reload
    expect(state.endorsement_count).to eq(1)
    expect(state.lock_version).to eq(2)
    expect(state.reviewed_at).to be_present
  end
end
