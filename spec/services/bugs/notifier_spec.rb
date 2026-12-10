require "rails_helper"

RSpec.describe Bugs::Notifier do
  let(:state) { seeded }
  let(:alice) { create(:user) }
  let(:bob) { create(:user) }

  it "tells earlier reviewers about a change, not the changer" do
    Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: alice)
    Bugs::Log.record!(topic_id: state.topic_id, kind: "edit", user: bob, diff: { "impact" => %w[low high] })
    expect(Activity.where(activity_type: "bug_changed").pluck(:user_id)).to eq([ alice.id ])
    expect(Activity.find_by(user: alice).subject).to be_a(WikiEdit)
  end

  context "with an active hold" do
    before { create(:triage_hold, topic: state.topic) }

    def edit_by_bob
      Bugs::Log.record!(topic_id: state.topic_id, kind: "edit", user: bob, diff: { "impact" => %w[low high] })
    end

    it "does not notify a non-admin reviewer" do
      Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: alice)
      edit_by_bob
      expect(Activity.count).to eq(0)
    end

    it "still notifies an admin reviewer" do
      admin = create(:user, admin: true)
      Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: admin)
      edit_by_bob
      expect(Activity.pluck(:user_id)).to eq([ admin.id ])
    end
  end

  context "with a link to a held thread" do
    let(:held) { seeded.tap { |s| create(:triage_hold, topic: s.topic) } }

    def link_by_bob
      Bugs::Log.record!(topic_id: state.topic_id, kind: "link_add", user: bob, diff: { "other_topic_id" => held.topic_id })
    end

    it "does not notify a non-admin reviewer" do
      Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: alice)
      link_by_bob
      expect(Activity.count).to eq(0)
    end

    it "still notifies an admin reviewer" do
      admin = create(:user, admin: true)
      Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: admin)
      link_by_bob
      expect(Activity.pluck(:user_id)).to eq([ admin.id ])
    end
  end

  it "does not notify on a later agree" do
    Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: alice)
    Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: create(:user))
    expect(Activity.count).to eq(0)
  end

  it "skips bots" do
    bot = create(:user, username: User::BOT_USERNAMES.first)
    Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: bot)
    Bugs::Log.record!(topic_id: state.topic_id, kind: "edit", user: bob, diff: { "impact" => %w[low high] })
    expect(Activity.count).to eq(0)
  end

  it "stays quiet for an empty diff" do
    Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: alice)
    Bugs::Log.record!(topic_id: state.topic_id, kind: "llm_rerun")
    expect(Activity.count).to eq(0)
  end
end
