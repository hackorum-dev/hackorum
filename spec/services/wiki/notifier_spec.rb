require "rails_helper"

RSpec.describe Wiki::Notifier do
  let(:group) { create(:feature_group) }
  let(:alice) { create(:user) }
  let(:bob) { create(:user) }

  def log(kind, user, **extra)
    Wiki::Log.record!(domain: "tree", kind: kind, feature_group_id: group.id, user: user, **extra)
  end

  it "notifies earlier tree reviewers with feature_changed" do
    log("agree", alice)
    log("rename", bob, diff: { "name" => %w[a b] })
    expect(Activity.where(activity_type: "feature_changed").pluck(:user_id)).to eq([ alice.id ])
  end

  it "does not notify bug reviewers about tree edits" do
    state = create(:bug_state)
    Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: alice)
    log("rename", bob, diff: { "name" => %w[a b] })
    expect(Activity.count).to eq(0)
  end
end
