require "rails_helper"

RSpec.describe Bugs::Review do
  let(:user) { create(:user) }

  def review(state_or_topic, as: user)
    topic = state_or_topic.is_a?(BugState) ? state_or_topic.topic : state_or_topic
    described_class.new(topic: topic, user: as)
  end

  def same_values(state, **over)
    { "verdict" => state.verdict, "impact" => state.impact, "effect" => state.effect,
      "affected_versions" => state.affected_versions }.merge(over.stringify_keys)
  end

  it "rejects a stale lock_version" do
    state = create(:bug_state)
    loaded = state.lock_version
    described_class.new(topic: state.topic, user: create(:user)).agree!(lock_version: loaded)
    expect { described_class.new(topic: state.topic, user: create(:user)).edit!(lock_version: loaded, attrs: { "verdict" => "needs_info", "affected_versions" => [] }) }
      .to raise_error(Bugs::Review::Stale)
    expect(state.reload.verdict).to eq("confirmed_bug")
  end

  it "pins the group when someone agrees" do
    state = create(:bug_state)
    create(:feature_group_topic, topic: state.topic, source: "llm")
    described_class.new(topic: state.topic, user: create(:user)).agree!(lock_version: state.lock_version)
    expect(FeatureGroupTopic.find_by(topic_id: state.topic_id).source).to eq("human")
  end

  it "pins an empty group when the thread has none" do
    state = create(:bug_state)
    edit = review(state).agree!(lock_version: nil)
    expect(edit).to have_attributes(kind: "agree", user: user, endorses: true)
    expect(FeatureGroupTopic.find_by(topic_id: state.topic_id)).to have_attributes(feature_group_id: nil, source: "human")
  end

  it "refuses a second agree on the same version" do
    state = create(:bug_state)
    review(state).agree!(lock_version: nil)
    expect { review(state).agree!(lock_version: nil) }.to raise_error(Bugs::Review::Invalid, "You already agree with this version")
    expect(WikiEdit.count).to eq(1)
  end

  it "refuses an unchanged edit by someone who agrees" do
    state = create(:bug_state)
    review(state).agree!(lock_version: nil)
    expect { review(state).edit!(lock_version: nil, attrs: same_values(state.reload)) }.to raise_error(Bugs::Review::Invalid, "You already agree with this version")
    expect(WikiEdit.count).to eq(1)
  end

  it "lets the same user agree again after another edit" do
    state = create(:bug_state)
    review(state).agree!(lock_version: nil)
    review(state, as: create(:user)).edit!(lock_version: nil, attrs: same_values(state.reload, impact: "high"))
    expect(review(state).agree!(lock_version: nil).kind).to eq("agree")
  end

  it "refuses bad link targets" do
    state = create(:bug_state)
    review = described_class.new(topic: state.topic, user: create(:user))
    held = create(:bug_state).topic.tap { |t| create(:triage_hold, topic: t) }
    [ state.topic, create(:topic), held ].each do |other|
      expect { review.add_link!(other, lock_version: state.reload.lock_version) }.to raise_error(Bugs::Review::Invalid)
    end
    [ create(:topic), held ].each do |other|
      expect { review.add_link!(other, lock_version: nil) }.to raise_error(Bugs::Review::Invalid, "That thread can not be linked.")
      expect { review.remove_link!(other, lock_version: nil) }.to raise_error(Bugs::Review::Invalid) { |e| expect(e.message).not_to include(other.id.to_s) }
    end
  end

  it "refuses a merged-away thread and an existing link" do
    state = create(:bug_state)
    merged = seeded.topic
    merged.update!(merged_into_topic: create(:topic))
    linked = seeded.topic
    TriageLink.upsert_pair!(state.topic_id, linked.id, evidence: "judged", source: "agent")
    expect { review(state).add_link!(merged, lock_version: nil) }.to raise_error(Bugs::Review::Stale)
    expect { review(state).add_link!(linked, lock_version: nil) }.to raise_error(Bugs::Review::Invalid)
  end

  describe "#edit!" do
    it "writes only the changed fields" do
      state = create(:bug_state)
      edit = review(state).edit!(lock_version: state.lock_version, attrs: same_values(state, impact: "high"))
      expect(edit).to have_attributes(kind: "edit", diff: { "impact" => %w[low high] })
      expect(state.reload).to have_attributes(impact: "high", human: true, endorsement_count: 1)
    end

    it "clears impact and effect when the verdict is not a bug" do
      state = create(:bug_state)
      edit = review(state).edit!(lock_version: nil, attrs: same_values(state, verdict: "likely_not_a_bug"))
      expect(edit.diff).to eq("verdict" => %w[confirmed_bug likely_not_a_bug], "impact" => [ "low", nil ], "effect" => [ "error", nil ])
      expect(state.reload).to have_attributes(verdict: "likely_not_a_bug", impact: nil, effect: nil)
    end

    it "agrees when nothing changed" do
      state = create(:bug_state)
      expect(review(state).edit!(lock_version: nil, attrs: same_values(state)).kind).to eq("agree")
    end

    it "refuses bad values" do
      state = create(:bug_state)
      expect { review(state).edit!(lock_version: nil, attrs: same_values(state, impact: "huge")) }.to raise_error(Bugs::Review::Invalid)
      expect(WikiEdit.count).to eq(0)
    end

    it "saves a state with odd LLM versions, refuses new junk" do
      state = create(:bug_state, affected_versions: [ "17", "all supported" ])
      review(state).edit!(lock_version: nil, attrs: same_values(state, impact: "high"))
      expect(state.reload.impact).to eq("high")
      expect { review(state).edit!(lock_version: nil, attrs: same_values(state, affected_versions: [ "17", "junk" ])) }
        .to raise_error(Bugs::Review::Invalid, "bad version junk")
    end

    it "needs an impact when switching to a confirmed bug" do
      state = create(:bug_state, verdict: "needs_info", impact: nil, effect: nil)
      expect { review(state).edit!(lock_version: nil, attrs: same_values(state, verdict: "confirmed_bug", effect: "crash")) }
        .to raise_error(Bugs::Review::Invalid, "A confirmed bug needs an impact")
    end

    it "syncs bot tags only when verdict or impact changed" do
      state = create(:bug_state)
      expect(Bugs::BotTags).to receive(:sync!).once
      review(state).edit!(lock_version: nil, attrs: same_values(state, affected_versions: %w[16 17]))
      review(state).edit!(lock_version: nil, attrs: same_values(state.reload, impact: "medium"))
      expect(state.reload.affected_versions).to eq(%w[16 17])
    end
  end

  describe "text" do
    it "logs a text-only edit and reverts it" do
      state = create(:bug_state, summary: "Old words", impact_note: "Old note")
      expect(Bugs::BotTags).to receive(:sync!).twice
      edit = review(state).edit!(lock_version: nil, attrs: same_values(state, summary: "New words"))
      expect(edit).to have_attributes(kind: "edit", diff: { "summary" => [ "Old words", "New words" ] })
      expect(state.reload).to have_attributes(summary: "New words", impact_note: "Old note")
      back = review(state).revert!(edit, lock_version: nil)
      expect(back.diff).to eq("summary" => [ "New words", "Old words" ])
      expect(state.reload.summary).to eq("Old words")
    end

    it "logs an impact note change, agrees when text is the same" do
      state = create(:bug_state, summary: "Words", impact_note: nil)
      expect(Bugs::BotTags).not_to receive(:sync!)
      edit = review(state).edit!(lock_version: nil, attrs: same_values(state, summary: "Words", impact_note: "Why"))
      expect(edit.diff).to eq("impact_note" => [ nil, "Why" ])
      expect(review(state, as: create(:user)).edit!(lock_version: nil, attrs: same_values(state.reload, summary: "Words", impact_note: "Why")).kind).to eq("agree")
    end

    it "agrees on stored text sent back with CRLF and padding" do
      state = create(:bug_state, summary: "Line one\nLine two", impact_note: "Note")
      edit = review(state).edit!(lock_version: nil, attrs: same_values(state, summary: " Line one\r\nLine two \r\n", impact_note: "Note\r\n"))
      expect(edit.kind).to eq("agree")
    end

    it "saves a verdict edit with unchanged over-limit or blank stored summary" do
      long = "x" * (Bugs::Values::TEXT_LIMIT + 1)
      [ long, "", nil ].each do |stored|
        state = create(:bug_state, summary: stored)
        edit = review(state).edit!(lock_version: nil, attrs: same_values(state, verdict: "needs_info", summary: stored.to_s))
        expect(edit.diff.keys).to eq(%w[verdict impact effect])
        expect(state.reload).to have_attributes(verdict: "needs_info", summary: stored)
      end
    end

    it "reverts to a blank stored summary" do
      state = create(:bug_state, summary: "")
      allow(Bugs::BotTags).to receive(:sync!)
      edit = review(state).edit!(lock_version: nil, attrs: same_values(state, summary: "New"))
      review(state).revert!(edit, lock_version: nil)
      expect(state.reload.summary).to eq("")
    end

    it "refuses a blank summary" do
      state = create(:bug_state, summary: "Words")
      expect { review(state).edit!(lock_version: nil, attrs: same_values(state, summary: "")) }
        .to raise_error(Bugs::Review::Invalid, "Summary can not be blank")
    end

    it "take_llm! keeps edited text" do
      run = create(:triage_run, verdict: "confirmed_bug", impact: "high", result: triage_result("summary" => "LLM words"))
      state = create(:bug_state, topic: run.topic, triage_run: run, human: true, llm_differs: true, summary: "Human words")
      allow(Bugs::BotTags).to receive(:sync!)
      review(state).take_llm!(lock_version: nil)
      expect(state.reload.summary).to eq("Human words")
    end
  end

  it "takes the LLM values and clears llm_differs" do
    run = create(:triage_run, verdict: "confirmed_bug", impact: "high",
                              result: { "impact" => { "effect" => "crash" }, "affected_versions" => %w[17 16] })
    state = create(:bug_state, topic: run.topic, triage_run: run, human: true, llm_differs: true)
    expect(Bugs::BotTags).to receive(:sync!)
    edit = review(state).take_llm!(lock_version: state.lock_version)
    expect(edit.diff).to eq("impact" => %w[low high], "effect" => %w[error crash], "affected_versions" => [ [ "17" ], %w[16 17] ])
    expect(state.reload).to have_attributes(impact: "high", effect: "crash", affected_versions: %w[16 17], llm_differs: false)
  end

  it "holds the versions of the run to the limits, unless the bug has them" do
    allow(Bugs::BotTags).to receive(:sync!)
    [ [ "12345678901" ], (1..31).map(&:to_s), [ "17" ] * 31 ].each do |versions|
      run = create(:triage_run, verdict: "confirmed_bug", impact: "high",
                                result: { "impact" => { "effect" => "crash" }, "affected_versions" => versions })
      state = create(:bug_state, topic: run.topic, triage_run: run, human: true, llm_differs: true)
      expect { review(state).take_llm!(lock_version: nil) }.to raise_error(Bugs::Review::Invalid, /10 characters|30 versions/)
      expect(state.reload).to have_attributes(impact: "low", affected_versions: [ "17" ], llm_differs: true)
      expect(WikiEdit.where(topic_id: state.topic_id)).to be_empty

      state.update!(affected_versions: versions)
      review(state).take_llm!(lock_version: nil)
      expect(state.reload).to have_attributes(impact: "high", affected_versions: versions, llm_differs: false)
    end
  end

  describe "triage coupling" do
    it "triage agree also agrees with the classification" do
      state = create(:bug_state)
      cls = create(:classification_state, topic: state.topic, kind: "bug")
      review(state).agree!(lock_version: nil)
      expect(WikiEdit.where(topic_id: state.topic_id).pluck(:domain, :kind)).to contain_exactly(%w[bug agree], %w[classification agree])
      expect(cls.reload).to have_attributes(human: true, endorsement_count: 1)
    end

    it "does not agree twice with the classification" do
      state = create(:bug_state)
      create(:classification_state, topic: state.topic, kind: "bug")
      Classify::Review.new(topic: state.topic, user: user).agree!(lock_version: nil)
      review(state).agree!(lock_version: nil)
      expect(WikiEdit.where(domain: "classification").count).to eq(1)
    end

    it "triage edit agrees with the classification" do
      state = create(:bug_state)
      create(:classification_state, topic: state.topic, kind: "bug")
      review(state).edit!(lock_version: nil, attrs: same_values(state, impact: "high"))
      expect(WikiEdit.where(domain: "classification", user: user).pluck(:kind)).to eq([ "agree" ])
    end

    it "group edit from the triage dialog logs one classification group row" do
      state = create(:bug_state)
      create(:classification_state, topic: state.topic, kind: "bug")
      group = create(:feature_group, area: true)
      review(state).set_group!(group, lock_version: state.lock_version)
      rows = WikiEdit.where(topic_id: state.topic_id)
      expect(rows.pluck(:domain, :kind)).to eq([ %w[classification group] ])
    end
  end

  describe "#set_group!" do
    it "moves the thread, logs and refreshes both groups" do
      state = create(:bug_state)
      create(:classification_state, topic: state.topic, kind: "bug")
      old_group, new_group = create_list(:feature_group, 2)
      create(:feature_group_topic, topic: state.topic, feature_group: old_group)
      expect(FeatureGroups::Versions).to receive(:refresh_isolated!).with([ old_group.id, new_group.id ])
      edit = review(state).set_group!(new_group, lock_version: state.lock_version)
      expect(edit).to have_attributes(kind: "group", diff: { "feature_group_id" => [ old_group.id, new_group.id ] })
      expect(FeatureGroupTopic.find_by(topic_id: state.topic_id)).to have_attributes(feature_group_id: new_group.id, source: "human")
    end

    it "follows a merged group and works without a state" do
      topic = create(:topic)
      gone, kept = create_list(:feature_group, 2)
      gone.update!(merged_into: kept)
      expect(review(topic).set_group!(gone, lock_version: 3)).to have_attributes(kind: "group")
      expect(FeatureGroupTopic.find_by(topic_id: topic.id)).to have_attributes(feature_group_id: kept.id, source: "human")
      expect(WikiEdit.pluck(:domain, :kind)).to eq([ %w[classification group] ])
    end

    it "logs one classification group row without a classification state, and reverts it" do
      state = create(:bug_state)
      group = create(:feature_group)
      edit = review(state).set_group!(group, lock_version: state.lock_version)
      expect(WikiEdit.pluck(:domain, :kind)).to eq([ %w[classification group] ])
      expect(ClassificationState.count).to eq(0)
      reverted = review(state).revert!(edit, lock_version: nil)
      expect(reverted).to have_attributes(kind: "group", reverted_edit_id: edit.id)
      expect(FeatureGroupTopic.find_by(topic_id: state.topic_id).feature_group_id).to be_nil
    end

    it "refuses a category" do
      state = create(:bug_state)
      cat = create(:feature_group, category: true)
      expect { review(state).set_group!(cat, lock_version: state.lock_version) }.to raise_error(Bugs::Review::Invalid)
      expect(FeatureGroupTopic.find_by(topic_id: state.topic_id)).to be_nil
    end
  end

  describe "links" do
    it "adds a link over an earlier dismissal and mirrors it" do
      state = create(:bug_state)
      other = seeded
      Triage::Dismissals.dismiss_link!(state.topic_id, other.topic_id, by: user)
      edit = review(state).add_link!(other.topic, lock_version: state.lock_version)
      expect(TriageLink.sole).to have_attributes(evidence: "human", source: "human")
      expect(TriageDismissal.count).to eq(0)
      expect(edit).to have_attributes(kind: "link_add", endorses: true, diff: { "other_topic_id" => other.topic_id, "relation" => "same_bug" })
      mirror = WikiEdit.find_by(topic_id: other.topic_id)
      expect(mirror).to have_attributes(kind: "link_add", endorses: false, user: user, diff: { "other_topic_id" => state.topic_id, "relation" => "same_bug" })
      expect(FeatureGroupTopic.find_by(topic_id: state.topic_id).source).to eq("human")
    end

    it "removes a link so the agent can not add it back" do
      state = create(:bug_state)
      other = seeded
      TriageLink.upsert_pair!(state.topic_id, other.topic_id, evidence: "judged", source: "agent")
      edit = review(state).remove_link!(other.topic, lock_version: state.lock_version)
      expect(edit).to have_attributes(kind: "link_remove", diff: { "other_topic_id" => other.topic_id })
      expect(WikiEdit.find_by(topic_id: other.topic_id)).to have_attributes(kind: "link_remove", endorses: false)
      expect(TriageLink.count).to eq(0)
      expect(TriageLink.upsert_pair!(state.topic_id, other.topic_id, evidence: "judged", source: "agent")).to be_nil
    end

    it "adds a fix together link" do
      state = create(:bug_state)
      other = seeded
      edit = review(state).add_link!(other.topic, lock_version: nil, relation: "fix_together")
      expect(TriageLink.sole).to have_attributes(relation: "fix_together", evidence: "human")
      expect(edit.diff).to eq("other_topic_id" => other.topic_id, "relation" => "fix_together")
      expect(WikiEdit.find_by(topic_id: other.topic_id).diff).to eq("other_topic_id" => state.topic_id, "relation" => "fix_together")
      expect { review(state).add_link!(seeded.topic, lock_version: nil, relation: "bogus") }.to raise_error(Bugs::Review::Invalid)
    end

    it "changes the link kind on both threads and reverts it" do
      state = create(:bug_state)
      other = seeded
      TriageLink.upsert_pair!(state.topic_id, other.topic_id, evidence: "judged", source: "agent")
      edit = review(state).set_link_relation!(other.topic, "fix_together", lock_version: state.lock_version)
      expect(TriageLink.sole.relation).to eq("fix_together")
      expect(edit).to have_attributes(kind: "link_relation", endorses: true, diff: { "other_topic_id" => other.topic_id, "relation" => %w[same_bug fix_together] })
      expect(WikiEdit.find_by(topic_id: other.topic_id))
        .to have_attributes(kind: "link_relation", endorses: false, diff: { "other_topic_id" => state.topic_id, "relation" => %w[same_bug fix_together] })
      back = review(state).revert!(edit, lock_version: nil)
      expect(back).to have_attributes(kind: "link_relation", reverted_edit_id: edit.id, diff: { "other_topic_id" => other.topic_id, "relation" => %w[fix_together same_bug] })
      expect(TriageLink.sole.relation).to eq("same_bug")
    end

    it "refuses a link kind change without a link, to a bad or same kind" do
      state = create(:bug_state)
      other = seeded
      expect { review(state).set_link_relation!(other.topic, "fix_together", lock_version: nil) }.to raise_error(Bugs::Review::Invalid)
      TriageLink.upsert_pair!(state.topic_id, other.topic_id, evidence: "judged", source: "agent")
      %w[same_bug bogus].each do |relation|
        expect { review(state).set_link_relation!(other.topic, relation, lock_version: nil) }.to raise_error(Bugs::Review::Invalid)
      end
    end

    it "restores the kind when a removal is reverted" do
      state = create(:bug_state)
      other = seeded
      review(state).add_link!(other.topic, lock_version: nil, relation: "fix_together")
      removed = review(state).remove_link!(other.topic, lock_version: nil)
      review(state).revert!(removed, lock_version: nil)
      expect(TriageLink.sole.relation).to eq("fix_together")
    end

    it "lets an admin remove a link without states and refuses a second removal" do
      a, b = create_list(:topic, 2)
      admin = create(:user, admin: true)
      TriageLink.upsert_pair!(a.id, b.id, evidence: "judged", source: "agent")
      expect { review(a).remove_link!(b, lock_version: nil) }.to raise_error(Bugs::Review::Invalid)
      expect(review(a, as: admin).remove_link!(b, lock_version: nil)).to be_nil
      expect(TriageLink.count).to eq(0)
      expect(FeatureGroupTopic.count).to eq(0)
      expect { review(a, as: admin).remove_link!(b, lock_version: nil) }.to raise_error(Bugs::Review::Invalid)
    end
  end

  describe "#dismiss_suggestion!" do
    def suggest(state, other)
      state.triage_run.update!(result: triage_result("related" => [ { "topic_id" => other.id, "relation" => "same_area", "evidence" => "e" } ]))
    end

    def suggested(state)
      Bugs::Suggestions.for(state.topic, Bugs::Visibility.new(user)).map { |s| s[:topic] }
    end

    it "hides the suggestion and its revert brings it back" do
      state = seeded
      other = seeded.topic
      suggest(state, other)
      edit = review(state).dismiss_suggestion!(other, lock_version: state.lock_version)
      expect(edit).to have_attributes(kind: "suggestion_dismiss", endorses: true, diff: { "other_topic_id" => other.id })
      expect(TriageDismissal.sole).to have_attributes(dismissed_by: user, topic_id: [ state.topic_id, other.id ].min)
      expect(WikiEdit.where(topic_id: other.id)).to be_empty
      expect(suggested(state)).to eq([])
      back = review(state).revert!(edit, lock_version: nil)
      expect(back).to have_attributes(kind: "suggestion_dismiss", reverted_edit_id: edit.id, diff: { "other_topic_id" => other.id, "restored" => true })
      expect(TriageDismissal.count).to eq(0)
      expect(suggested(state)).to eq([ other ])
      again = review(state).revert!(back, lock_version: nil)
      expect(again).to have_attributes(kind: "suggestion_dismiss", reverted_edit_id: back.id, diff: { "other_topic_id" => other.id })
      expect(suggested(state)).to eq([])
    end

    it "refuses a thread that is not a current suggestion" do
      state = seeded
      other = seeded.topic
      expect { review(state).dismiss_suggestion!(other, lock_version: nil) }.to raise_error(Bugs::Review::Invalid)
      suggest(state, other)
      held = create(:triage_hold, topic: other)
      expect { review(state).dismiss_suggestion!(other, lock_version: nil) }.to raise_error(Bugs::Review::Invalid)
      held.destroy!
      expect { review(state).dismiss_suggestion!(other, lock_version: state.lock_version - 1) }.to raise_error(Bugs::Review::Stale)
      expect(TriageDismissal.count).to eq(0)
    end

    it "keeps a newer dismissal on revert" do
      state = seeded
      other = seeded.topic
      suggest(state, other)
      edit = review(state).dismiss_suggestion!(other, lock_version: nil)
      TriageDismissal.delete_all
      Triage::Dismissals.dismiss_link!(state.topic_id, other.id, by: create(:user))
      expect { review(state).revert!(edit, lock_version: nil) }.to raise_error(Bugs::Review::Invalid)
      expect(TriageDismissal.count).to eq(1)
    end
  end

  describe "#revert!" do
    it "restores the old values of an edit" do
      state = create(:bug_state)
      changed = review(state, as: create(:user)).edit!(lock_version: nil, attrs: same_values(state, verdict: "needs_info"))
      edit = review(state).revert!(changed, lock_version: state.reload.lock_version)
      expect(edit).to have_attributes(kind: "edit", reverted_edit_id: changed.id,
                                      diff: { "verdict" => %w[needs_info confirmed_bug], "impact" => [ nil, "low" ], "effect" => [ nil, "error" ] })
      expect(state.reload).to have_attributes(verdict: "confirmed_bug", impact: "low", effect: "error")
    end

    it "restores a confirmed bug with a blank effect and odd versions" do
      state = create(:bug_state, effect: nil, affected_versions: [ "supported" ])
      changed = review(state).edit!(lock_version: nil, attrs: same_values(state, verdict: "needs_info", affected_versions: []))
      review(state).revert!(changed, lock_version: nil)
      expect(state.reload).to have_attributes(verdict: "confirmed_bug", impact: "low", effect: nil, affected_versions: [ "supported" ])
    end

    it "holds old values to the limits" do
      long = "x" * 4001
      state = create(:bug_state, summary: long, affected_versions: [ "all supported" ])
      text = review(state).edit!(lock_version: nil, attrs: same_values(state, summary: "short"))
      versions = review(state).edit!(lock_version: nil, attrs: same_values(state.reload, affected_versions: %w[17]))
      expect { review(state).revert!(text, lock_version: nil) }.to raise_error(Bugs::Review::Invalid, /longer than 4000/)
      expect { review(state).revert!(versions, lock_version: nil) }.to raise_error(Bugs::Review::Invalid, /longer than 10/)
      expect(state.reload).to have_attributes(summary: "short", affected_versions: %w[17])
    end

    it "follows a linked thread that was merged" do
      state = create(:bug_state)
      other = seeded.topic
      added = review(state).add_link!(other, lock_version: nil)
      target = create(:topic)
      TopicMergeService.new(source_topic: other, target_topic: target, merged_by: create(:user, admin: true)).call
      review(state).revert!(added, lock_version: nil)
      expect(TriageLink.count).to eq(0)
      expect(WikiEdit.where(kind: "link_remove").pluck(:topic_id)).to contain_exactly(state.topic_id, target.id)
    end

    it "restores the old group" do
      state = create(:bug_state)
      create(:classification_state, topic: state.topic, kind: "bug")
      group = create(:feature_group)
      changed = review(state).set_group!(group, lock_version: nil)
      edit = review(state).revert!(changed, lock_version: nil)
      expect(edit).to have_attributes(kind: "group", reverted_edit_id: changed.id, diff: { "feature_group_id" => [ group.id, nil ] })
      expect(FeatureGroupTopic.find_by(topic_id: state.topic_id).feature_group_id).to be_nil
    end

    it "undoes link adds and removals" do
      state = create(:bug_state)
      other = seeded
      added = review(state).add_link!(other.topic, lock_version: nil)
      removed = review(state).revert!(added, lock_version: nil)
      expect(removed).to have_attributes(kind: "link_remove", reverted_edit_id: added.id)
      expect(TriageLink.count).to eq(0)
      readded = review(state).revert!(removed, lock_version: nil)
      expect(readded).to have_attributes(kind: "link_add", reverted_edit_id: removed.id)
      expect(TriageLink.sole.evidence).to eq("human")
    end

    it "refuses agreements, other threads' edits and no-op reverts" do
      state = create(:bug_state)
      agree = review(state).agree!(lock_version: nil)
      foreign = review(seeded).agree!(lock_version: nil)
      foreign.update_columns(kind: "edit", diff: { "impact" => %w[high low] })
      changed = review(state).edit!(lock_version: nil, attrs: same_values(state, impact: "high"))
      review(state).edit!(lock_version: nil, attrs: same_values(state.reload, impact: "low"))
      [ agree, foreign, changed ].each do |edit|
        expect { review(state).revert!(edit, lock_version: nil) }.to raise_error(Bugs::Review::Invalid)
      end
    end
  end
end
