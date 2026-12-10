require "rails_helper"

RSpec.describe BugsHelper, type: :helper do
  let(:viewer) { create(:user) }

  before { user = viewer; helper.define_singleton_method(:current_user) { user } }

  def edit(kind, user: nil, **attrs)
    build(:wiki_edit, kind: kind, user: user, **attrs)
  end

  it "describes agreements and edits" do
    alice = create(:user, username: "alice")
    expect(helper.bug_edit_line(edit("agree", user: alice))).to eq("alice agreed")
    line = helper.bug_edit_line(edit("edit", user: alice, diff: { "impact" => %w[low high], "affected_versions" => [ %w[15 16], %w[15 17] ] }))
    expect(line).to eq("alice changed impact low -> high, versions +17 -16")
  end

  it "describes text edits" do
    alice = create(:user, username: "alice")
    expect(helper.bug_edit_line(edit("edit", user: alice, diff: { "summary" => %w[a b] }))).to eq("alice changed the summary")
    line = helper.bug_edit_line(edit("edit", user: alice, diff: { "summary" => %w[a b], "impact_note" => [ nil, "c" ], "impact" => %w[low high] }))
    expect(line).to eq("alice changed the summary and the impact explanation, impact low -> high")
  end

  it "describes group moves" do
    carol = create(:user, username: "carol")
    old = create(:feature_group, name: "JIT compilation")
    new = create(:feature_group, name: "Logical replication")
    expect(helper.bug_edit_line(edit("group", user: carol, diff: { "feature_group_id" => [ old.id, new.id ] })))
      .to eq("carol moved it to Logical replication (was JIT compilation)")
    expect(helper.bug_edit_line(edit("group", user: carol, diff: { "feature_group_id" => [ old.id, nil ] })))
      .to eq("carol moved it to no group (was JIT compilation)")
  end

  it "describes links, hiding invisible threads" do
    open_state = seeded
    held = seeded.tap { |s| create(:triage_hold, topic: s.topic) }
    dan = create(:user, username: "dan")
    expect(helper.bug_edit_line(edit("link_add", user: dan, diff: { "other_topic_id" => open_state.topic_id })))
      .to eq("dan linked ##{open_state.topic_id} #{open_state.topic.title}")
    expect(helper.bug_edit_line(edit("link_remove", user: dan, diff: { "other_topic_id" => held.topic_id })))
      .to eq("dan unlinked a hidden thread")
    expect(helper.bug_edit_line(edit("link_add", user: dan, endorses: false, diff: { "other_topic_id" => open_state.topic_id })))
      .to end_with("(from ##{open_state.topic_id})")
  end

  it "describes link kinds and suggestion dismissals" do
    other = seeded
    alice = create(:user, username: "alice")
    ref = "##{other.topic_id} #{other.topic.title}"
    expect(helper.bug_edit_line(edit("link_add", user: alice, diff: { "other_topic_id" => other.topic_id, "relation" => "same_bug" })))
      .to eq("alice linked #{ref} as same bug")
    expect(helper.bug_edit_line(edit("link_add", user: alice, diff: { "other_topic_id" => other.topic_id, "evidence" => "human" })))
      .to eq("alice linked #{ref}")
    expect(helper.bug_edit_line(edit("link_relation", user: alice, diff: { "other_topic_id" => other.topic_id, "relation" => %w[same_bug fix_together] })))
      .to eq("alice changed the link to #{ref} to fix together")
    expect(helper.bug_edit_line(edit("suggestion_dismiss", user: alice, diff: { "other_topic_id" => other.topic_id })))
      .to eq("alice dismissed the suggestion #{ref}")
    expect(helper.bug_edit_line(edit("suggestion_dismiss", user: alice, reverted_edit_id: 1, diff: { "other_topic_id" => other.topic_id, "restored" => true })))
      .to eq("reverted: alice restored the suggestion #{ref}")
  end

  it "describes system rows and reverts" do
    state = seeded
    expect(helper.bug_edit_line(edit("llm_rerun", diff: { "verdict" => %w[needs_info confirmed_bug], "triage_run_id" => 3 })))
      .to eq("LLM re-run: verdict needs_info -> confirmed_bug")
    expect(helper.bug_edit_line(edit("llm_link", diff: { "other_topic_id" => state.topic_id, "evidence" => "same_fix" })))
      .to eq("LLM linked ##{state.topic_id} #{state.topic.title} (same_fix)")
    expect(helper.bug_edit_line(edit("group_release"))).to eq("group released to the bot")
    expect(helper.bug_edit_line(edit("agree", user: create(:user, username: "al"), reverted_edit_id: 1))).to eq("reverted: al agreed")
  end

  it "describes group merges" do
    a = create(:feature_group, name: "JIT")
    b = create(:feature_group, name: "Other")
    expect(helper.bug_edit_line(edit("group_merge", diff: { "feature_group_id" => [ a.id, b.id ] })))
      .to eq("group JIT merged into Other")
  end

  it "describes automatic group moves" do
    a = create(:feature_group, name: "JIT")
    b = create(:feature_group, name: "Other")
    expect(helper.bug_edit_line(edit("group_auto", endorses: false, diff: { "feature_group_id" => [ a.id, b.id ] })))
      .to eq("area pass moved it to Other (was JIT)")
  end

  describe "#bug_review_status" do
    let(:alice) { create(:user, username: "alice") }
    let(:bob) { create(:user, username: "bob") }
    let(:carol) { create(:user, username: "carol") }

    def status(state)
      state.reload
      helper.bug_review_status(state, helper.bug_endorsers(state))
    end

    it "names the LLM, checkers, editors and stale states" do
      state = seeded
      expect(status(state)).to eq("LLM triage, not checked yet")

      Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: bob)
      Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: alice)
      expect(status(state)).to eq("Checked by alice, bob")

      travel 1.minute
      Bugs::Log.record!(topic_id: state.topic_id, kind: "edit", user: carol, diff: { "impact" => %w[low high] })
      expect(status(state)).to eq("Edited by carol")

      travel 1.minute
      Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: alice)
      expect(status(state)).to eq("Edited by carol, checked by alice")
    end

    it "names who checked a changed bug" do
      state = seeded
      Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: alice)
      state.reload.update!(edited_at: 1.minute.from_now, endorsement_count: 0)
      expect(state.review_state).to eq("stale")
      expect(status(state)).to eq("Changed since alice checked it")
    end
  end
end
