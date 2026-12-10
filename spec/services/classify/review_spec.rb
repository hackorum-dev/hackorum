require "rails_helper"

RSpec.describe Classify::Review do
  let(:user) { create(:user) }
  let(:topic) { create(:topic) }
  let(:area) { create(:feature_group, area: true) }

  before { Classify::Setup.call! }

  def review(as: user, on: topic)
    described_class.new(topic: on, user: as)
  end

  def state_for(topic, **attrs)
    create(:classification_state, topic: topic, kind: "bug", **attrs)
  end

  it "human-first save creates a human state and membership" do
    edit = review.save!(lock_version: nil, attrs: { "kind" => "feature", "size" => "minor", "enhancement" => "0" }, node: area)
    state = ClassificationState.find_by!(topic_id: topic.id)
    expect(state).to have_attributes(kind: "feature", size: "minor", enhancement: false, human: true)
    expect(FeatureGroupTopic.find_by(topic_id: topic.id)).to have_attributes(feature_group_id: area.id, source: "human")
    expect(edit).to be_a(WikiEdit)
    expect(WikiEdit.where(topic_id: topic.id).pluck(:kind)).to contain_exactly("edit", "group")
    expect(Classify::BotNote.new(topic).tags).to eq(%w[feature minor])
  end

  it "incomplete human-first answer is refused" do
    expect { review.save!(lock_version: nil, attrs: { "kind" => "feature" }, node: area) }
      .to raise_error(described_class::Invalid, "Pick a kind, size and feature")
    expect { review.save!(lock_version: nil, attrs: { "kind" => "bug" }, node: nil) }
      .to raise_error(described_class::Invalid, "Pick a kind, size and feature")
    expect(ClassificationState.count).to eq(0)
  end

  it "save with only a node change logs one group row" do
    state = state_for(topic)
    old = create(:feature_group, area: true)
    create(:feature_group_topic, topic: topic, feature_group: old)
    edit = review.save!(lock_version: state.lock_version, attrs: {}, node: area)
    expect(WikiEdit.all.map { |e| [ e.domain, e.kind ] }).to eq([ %w[classification group] ])
    expect(edit.diff).to eq("feature_group_id" => [ old.id, area.id ])
    expect(FeatureGroupTopic.find_by(topic_id: topic.id)).to have_attributes(feature_group_id: area.id, source: "human")
  end

  it "set_node! logs a group row without a state" do
    edit = review.set_node!(area)
    expect(edit).to have_attributes(kind: "group", domain: "classification")
    expect(review.revert!(edit, lock_version: nil).kind).to eq("group")
    expect { review.revert!(create(:wiki_edit, domain: "classification", topic: topic, kind: "edit", diff: {}), lock_version: nil) }
      .to raise_error(described_class::Invalid)
  end

  it "value change logs an edit and unchanged save agrees" do
    state_for(topic)
    edit = review.save!(lock_version: nil, attrs: { "kind" => "docs" }, node: nil)
    expect(edit).to have_attributes(kind: "edit", diff: { "kind" => %w[bug docs] })
    expect(review(as: create(:user)).save!(lock_version: nil, attrs: { "kind" => "docs" }, node: nil).kind).to eq("agree")
  end

  it "category node is refused" do
    state_for(topic)
    cat = create(:feature_group, category: true)
    expect { review.save!(lock_version: nil, attrs: {}, node: cat) }.to raise_error(described_class::Invalid)
  end

  it "stale lock_version raises Stale" do
    state = state_for(topic)
    loaded = state.lock_version
    review(as: create(:user)).agree!(lock_version: loaded)
    expect { review.agree!(lock_version: loaded) }.to raise_error(described_class::Stale)
  end

  it "refuses a second agree" do
    state_for(topic)
    review.agree!(lock_version: nil)
    expect { review.agree!(lock_version: nil) }.to raise_error(described_class::Invalid, "You already agree with this version")
  end

  it "take_llm restores run values" do
    run = create(:classification_run, topic: topic, kind: "refactor", not_a_bug: false)
    state = state_for(topic, classification_run: run, human: true, llm_differs: true)
    edit = review.take_llm!(lock_version: state.lock_version)
    expect(edit.diff).to eq("kind" => %w[bug refactor])
    expect(state.reload).to have_attributes(kind: "refactor", llm_differs: false)
  end

  it "revert of group restores old node" do
    state_for(topic)
    old = create(:feature_group, area: true)
    create(:feature_group_topic, topic: topic, feature_group: old)
    changed = review.save!(lock_version: nil, attrs: {}, node: area)
    edit = review.revert!(changed, lock_version: nil)
    expect(edit).to have_attributes(kind: "group", reverted_edit_id: changed.id)
    expect(FeatureGroupTopic.find_by(topic_id: topic.id).feature_group_id).to eq(old.id)
  end

  it "revert of edit restores old values" do
    state_for(topic)
    changed = review.save!(lock_version: nil, attrs: { "kind" => "docs" }, node: nil)
    review.revert!(changed, lock_version: nil)
    expect(ClassificationState.find_by(topic_id: topic.id).kind).to eq("bug")
  end

  describe "#create_feature!" do
    it "creates a human feature under an area" do
      group = review.create_feature!(name: "  New  thing ", area: area)
      expect(group).to have_attributes(name: "New thing", parent_id: area.id, source: "human")
    end

    it "refuses duplicates and non-areas" do
      create(:feature_group, name: "Thing", parent: area)
      expect { review.create_feature!(name: "thing", area: area) }.to raise_error(described_class::Invalid)
      expect { review.create_feature!(name: "x", area: create(:feature_group)) }.to raise_error(described_class::Invalid)
    end
  end
end
