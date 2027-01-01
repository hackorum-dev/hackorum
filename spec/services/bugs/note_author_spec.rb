require "rails_helper"

RSpec.describe Bugs::NoteAuthor do
  let(:topic) { create(:topic) }
  let(:alice) { create(:user, username: "alice") }
  let(:bob) { create(:user, username: "bob") }
  let!(:run) { create(:triage_run, topic:, verdict: "confirmed_bug", impact: "low", result: triage_result("summary" => "It fails.")) }
  let!(:state) { create(:bug_state, topic:, triage_run: run, summary: "It fails.") }

  before { allow(Bugs::BotTags).to receive(:sync!) }

  def review(user) = Bugs::Review.new(topic:, user:)

  def edit(user, **attrs)
    state.reload
    now = state.slice(:verdict, :impact, :effect, :affected_versions).to_h
    review(user).edit!(lock_version: nil, attrs: now.merge(attrs.stringify_keys))
  end

  def named(viewer: nil)
    author = described_class.for(topic.id, viewer:)
    author && (author.user&.username || "?")
  end

  it "names nobody without a difference to the run" do
    expect(named).to be_nil
    review(alice).agree!(lock_version: nil)
    expect(named).to be_nil
    edit(alice, affected_versions: %w[16 17])
    expect(named).to be_nil
  end

  %w[verdict impact summary].zip(%w[already_fixed high Broken.]).each do |field, value|
    it "names who set the #{field}" do
      edit(alice, field => value)
      expect(named).to eq("alice")
    end
  end

  it "names the newest author if the values have several" do
    edit(alice, summary: "Text of alice")
    edit(bob, impact: "high")
    expect(named).to eq("bob")
  end

  it "forgets an author whose value is gone" do
    edit(alice, summary: "Text of alice")
    changed = edit(bob, impact: "high")
    review(alice).revert!(changed, lock_version: nil)
    expect(named).to eq("alice")
    edit(bob, summary: "It fails.")
    expect(named).to be_nil
  end

  it "names who reverted a text back in" do
    edit(alice, summary: "Text of alice")
    removed = edit(alice, summary: "It fails.")
    review(bob).revert!(removed, lock_version: nil)
    expect(state.reload.summary).to eq("Text of alice")
    expect(named).to eq("bob")
  end

  it "names nobody if a person only agreed and a later run differs" do
    review(alice).agree!(lock_version: nil)
    newer = create(:triage_run, topic:, verdict: "already_fixed", impact: nil, result: triage_result("summary" => "Fixed."))
    state.reload.update!(triage_run: newer)
    expect(named).to be_nil
  end

  it "keeps the author of an account without a name" do
    edit(alice, impact: "high")
    alice.update_columns(username: nil)
    expect(named).to eq("?")
  end

  it "names nobody to those who can not see the triage" do
    edit(alice, impact: "high")
    create(:triage_hold, topic:)
    expect([ named, named(viewer: bob), named(viewer: create(:user, admin: true)) ]).to eq([ nil, nil, "alice" ])
  end

  it "follows the values into a merged thread" do
    edit(alice, impact: "high")
    target = create(:topic)
    TopicMergeService.new(source_topic: topic, target_topic: target, merged_by: create(:user, admin: true)).call
    expect(described_class.for(target.id, viewer: nil).user).to eq(alice)
  end
end
