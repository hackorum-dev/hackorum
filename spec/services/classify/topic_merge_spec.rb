require "rails_helper"

RSpec.describe Classify::TopicMerge do
  let(:admin) { create(:user, admin: true) }

  before { Classify::Setup.call! }

  def merge(src, dst)
    TopicMergeService.new(source_topic: src, target_topic: dst, merged_by: admin).call
  end

  it "keeps the target's note and membership, else takes the source's" do
    src, dst = create_list(:topic, 2)
    Classify::BotNote.new(src).write!(%w[bug])
    Classify::BotNote.new(dst).write!(%w[feature minor])
    g1 = create(:feature_group)
    create(:feature_group_topic, topic: src, feature_group: g1)
    merge(src, dst)
    expect(Note.where(topic: dst, author: Classify.bot_user).count).to eq(1)
    expect(Classify::BotNote.tags_by_topic([ dst.id ])[dst.id]).to eq(%w[feature minor])
    expect(dst.reload.feature_group_topic.feature_group).to eq(g1)
  end

  it "keeps the target's membership over the source's" do
    src, dst = create_list(:topic, 2)
    g1, g2 = create_list(:feature_group, 2)
    create(:feature_group_topic, topic: src, feature_group: g1)
    create(:feature_group_topic, topic: dst, feature_group: g2)
    merge(src, dst)
    expect(dst.reload.feature_group_topic.feature_group).to eq(g2)
    expect(FeatureGroupTopic.where(topic_id: src.id)).to be_empty
  end

  it "moves the source's bot note when the target has none" do
    src, dst = create_list(:topic, 2)
    Classify::BotNote.new(src).write!(%w[bug])
    merge(src, dst)
    expect(Classify::BotNote.tags_by_topic([ dst.id ])[dst.id]).to eq(%w[bug])
  end

  it "refreshes versions of the groups after the commits moved" do
    src, dst = create_list(:topic, 2)
    Classify::BotNote.new(src).write!(%w[feature major])
    create(:classification_state, topic: src, kind: "feature", size: "major", enhancement: false)
    create(:commit_topic, topic: src, commit: create(:commit, branches: %w[REL_19_STABLE master]))
    g1, g2 = create_list(:feature_group, 2)
    create(:feature_group_topic, topic: src, feature_group: g1)
    FeatureGroups::Versions.refresh!([ g1.id ])
    expect(g1.feature_group_versions.pluck(:major)).to eq([ 19 ])
    Classify::BotNote.new(dst).write!(%w[feature minor])
    create(:classification_state, topic: dst, kind: "feature", size: "minor", enhancement: false)
    create(:feature_group_topic, topic: dst, feature_group: g2)

    merge(src, dst)

    expect(g1.feature_group_versions.pluck(:major)).to be_empty
    expect(g2.feature_group_versions.pluck(:major)).to eq([ 19 ])
  end

  it "moves the membership and recomputes from the merged commits" do
    src, dst = create_list(:topic, 2)
    Classify::BotNote.new(dst).write!(%w[feature major])
    create(:classification_state, topic: dst, kind: "feature", size: "major", enhancement: false)
    create(:commit_topic, topic: src, commit: create(:commit, branches: %w[REL_19_STABLE master]))
    g1 = create(:feature_group)
    create(:feature_group_topic, topic: src, feature_group: g1)

    merge(src, dst)

    expect(g1.feature_group_versions.pluck(:major)).to eq([ 19 ])
  end

  describe "states" do
    it "human source state replaces llm target state" do
      src, dst = create_list(:topic, 2)
      create(:classification_state, topic: src, kind: "docs", human: true)
      kept = create(:classification_state, topic: dst, kind: "bug")
      merge(src, dst)
      expect(ClassificationState.where(topic_id: src.id)).to be_empty
      expect(kept.reload).to have_attributes(kind: "docs", human: true)
      expect(Classify::BotNote.new(dst).tags).to eq(%w[docs])
    end

    it "keeps a human target and moves history" do
      src, dst = create_list(:topic, 2)
      create(:classification_state, topic: src, kind: "docs", human: true)
      kept = create(:classification_state, topic: dst, kind: "bug", human: true)
      edit = create(:wiki_edit, domain: "classification", topic: src, kind: "agree")
      merge(src, dst)
      expect(kept.reload.kind).to eq("bug")
      expect(edit.reload.topic_id).to eq(dst.id)
      expect(kept.edited_at).to be_present
    end

    it "moves the source state when the target has none" do
      src, dst = create_list(:topic, 2)
      state = create(:classification_state, topic: src, kind: "docs")
      merge(src, dst)
      expect(state.reload.topic_id).to eq(dst.id)
    end
  end
end
