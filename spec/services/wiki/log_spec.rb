require "rails_helper"

RSpec.describe Wiki::Log do
  it "keeps domain endorsement counts apart" do
    bug = create(:bug_state)
    cls = create(:classification_state, topic: bug.topic)
    group = create(:feature_group)
    user = create(:user)
    described_class.record!(domain: "tree", kind: "agree", feature_group_id: group.id, user: user)
    expect(bug.reload.endorsement_count).to eq(0)
    expect(cls.reload.endorsement_count).to eq(0)
    described_class.record!(domain: "classification", kind: "agree", topic_id: bug.topic_id, user: user)
    described_class.record!(domain: "bug", kind: "agree", topic_id: bug.topic_id, user: user)
    expect([ bug, cls, group ].map { |r| r.reload.endorsement_count }).to eq([ 1, 1, 1 ])
  end

  it "bumps feature group edited_at on rename" do
    group = create(:feature_group)
    described_class.record!(domain: "tree", kind: "agree", feature_group_id: group.id, user: create(:user))
    expect(group.reload.edited_at).to be_nil
    described_class.record!(domain: "tree", kind: "rename", feature_group_id: group.id, user: create(:user),
                            diff: { "name" => %w[a b] })
    expect(group.reload).to have_attributes(human: true, endorsement_count: 1)
    expect(group.edited_at).not_to be_nil
  end

  it "returns nil for a missing subject" do
    expect(described_class.record!(domain: "tree", kind: "agree", feature_group_id: 0, user: create(:user))).to be_nil
  end

  it "keeps the bug log working through the wrapper" do
    state = create(:bug_state)
    Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: create(:user))
    expect(state.reload.endorsement_count).to eq(1)
    expect(WikiEdit.pluck(:domain)).to eq([ "bug" ])
  end
end
