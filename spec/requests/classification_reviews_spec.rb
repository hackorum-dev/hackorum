require "rails_helper"

RSpec.describe "Classification review", type: :request do
  let(:topic) { create(:topic) }
  let(:category) { create(:feature_group, category: true, name: "Replication") }
  let(:area) { create(:feature_group, area: true, parent: category, name: "pg_upgrade") }
  let(:feature) { create(:feature_group, parent: area, name: "pg_upgrade of slots") }
  let(:user) { create(:user) }
  let(:stale_msg) { "Someone changed this classification since you loaded the page. Check the current version and try again." }

  before do
    Classify::Setup.call!
    allow_any_instance_of(Classify::BotNote).to receive(:write_state!)
  end

  it "redirects signed out users to sign in" do
    post agree_topic_classification_review_path(topic), params: { lock_version: 0 }
    expect(response).to redirect_to(new_session_path)
  end

  context "signed in" do
    before { sign_in_as(user) }

    def classified(**attrs)
      create(:classification_state, { topic: topic, kind: "feature", size: "minor", enhancement: false }.merge(attrs)).tap do
        FeatureGroupTopic.create!(topic: topic, feature_group: feature, source: "seed")
      end
    end

    it "member saves a human-first classification" do
      patch topic_classification_review_path(topic), params: {
        lock_version: "new", node: feature.id, node_name: feature.name,
        classification: { kind: "feature", size: "moderate", enhancement: "1" }
      }
      expect(response).to redirect_to(topic_classification_path(topic))
      expect(flash[:notice]).to eq("Saved")
      expect(ClassificationState.find_by!(topic_id: topic.id)).to have_attributes(kind: "feature", size: "moderate", enhancement: true, human: true)
      expect(FeatureGroupTopic.find_by(topic_id: topic.id).feature_group_id).to eq(feature.id)
    end

    it "refuses a human-first save when someone classified meanwhile" do
      classified
      patch topic_classification_review_path(topic), params: {
        lock_version: "new", node: feature.id, classification: { kind: "bug" }
      }
      expect(flash[:alert]).to eq(stale_msg)
      expect(topic.reload && ClassificationState.find_by(topic_id: topic.id).kind).to eq("feature")
    end

    it "creates a new feature under an area" do
      patch topic_classification_review_path(topic), params: {
        lock_version: "new", new_feature_name: "Slot upgrade hints", new_feature_area: area.id,
        classification: { kind: "feature", size: "minor", enhancement: "0" }
      }
      expect(flash[:notice]).to eq("Saved")
      created = FeatureGroup.find_by!(name: "Slot upgrade hints")
      expect(created.parent_id).to eq(area.id)
      expect(FeatureGroupTopic.find_by(topic_id: topic.id).feature_group_id).to eq(created.id)
    end

    it "makes no feature for a save that is refused" do
      state = classified
      params = { new_feature_name: "Left over", new_feature_area: area.id, classification: { kind: "feature", size: "minor" } }
      patch topic_classification_review_path(topic), params: params.merge(lock_version: state.lock_version - 1)
      expect(flash[:alert]).to eq(stale_msg)
      stub_const("Wiki::Limits::EDITS", 0)
      patch topic_classification_review_path(topic), params: params.merge(lock_version: state.lock_version)
      expect(flash[:alert]).to include("limit of 0 changes")
      expect(FeatureGroup.where(name: "Left over")).to be_empty
      expect(WikiEdit.count).to eq(0)
    end

    it "refuses the form of a thread that was merged" do
      target = create(:topic)
      other = create(:classification_state, topic: target, kind: "feature", size: "minor", enhancement: false)
      topic.update!(merged_into_topic: target)
      patch topic_classification_review_path(topic), params: {
        lock_version: other.lock_version, new_feature_name: "Left over", new_feature_area: area.id,
        classification: { kind: "feature", size: "major" }
      }
      expect(response).to redirect_to(topic_classification_path(target))
      expect(flash[:alert]).to eq(ClassificationReviewsController::MERGED)
      expect([ other.reload.size, WikiEdit.count, FeatureGroup.where(name: "Left over").count ]).to eq([ "minor", 0, 0 ])
    end

    it "shows the other thread without the draft after a merge" do
      target = create(:topic)
      allow(Classify::Review).to receive(:new).and_wrap_original do |original, **args|
        Topic.where(id: topic.id).update_all(merged_into_topic_id: target.id)
        original.call(**args)
      end
      patch topic_classification_review_path(topic), params: {
        lock_version: "new", node: feature.id, node_name: "Typed draft name", classification: { kind: "bug" }
      }, headers: { "Turbo-Frame" => "topic-classification-modal" }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("merged into another one", topic_classification_review_path(target))
      expect(response.body).not_to include("Typed draft name")
      expect(ClassificationState.count).to eq(0)
    end

    it "refuses a category as node" do
      patch topic_classification_review_path(topic), params: {
        lock_version: "new", node: category.id, classification: { kind: "feature", size: "minor", enhancement: "0" }
      }
      expect(flash[:alert]).to include("category")
      expect(ClassificationState.count).to eq(0)
    end

    it "stale submit renders alert in frame" do
      state = classified
      patch topic_classification_review_path(topic), params: {
        lock_version: state.lock_version - 1, node: feature.id, node_name: "Typed draft name",
        classification: { kind: "feature", size: "major", enhancement: "0" }
      }, headers: { "Turbo-Frame" => "topic-classification-modal" }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("topic-classification-modal", stale_msg, "Typed draft name")
      expect(response.body).to match(/value="major"[^>]*checked|checked[^>]*value="major"/)
      expect(state.reload.size).to eq("minor")
    end

    it "unchecking not a bug clears it" do
      state = create(:classification_state, topic: topic, kind: "bug", not_a_bug: true)
      FeatureGroupTopic.create!(topic: topic, feature_group: feature, source: "seed")
      patch topic_classification_review_path(topic), params: {
        lock_version: state.lock_version, node: feature.id, classification: { kind: "bug", not_a_bug: "0" }
      }
      expect(flash[:notice]).to eq("Saved")
      expect(state.reload.not_a_bug).to eq(false)
    end

    it "treats a missing lock_version as stale" do
      classified
      post agree_topic_classification_review_path(topic)
      expect(flash[:alert]).to eq(stale_msg)
    end

    it "agrees, and a second agree shows already agree" do
      state = classified
      post agree_topic_classification_review_path(topic), params: { lock_version: state.lock_version }
      expect(flash[:notice]).to eq("Agreed")
      post agree_topic_classification_review_path(topic), params: { lock_version: state.reload.lock_version }
      expect(flash[:alert]).to eq("You already agree with this version")
    end

    it "takes llm values" do
      run = create(:classification_run, topic: topic, kind: "refactor")
      state = classified(classification_run: run, human: true, llm_differs: true)
      post take_llm_topic_classification_review_path(topic), params: { lock_version: state.lock_version }
      expect(flash[:notice]).to eq("LLM values taken")
      expect(state.reload.kind).to eq("refactor")
    end

    it "revert restores node, from the triage dialog back into the triage dialog", :aggregate_failures do
      other = create(:feature_group, parent: area, name: "Other")
      state = classified
      Classify::Review.new(topic: topic, user: user).set_node!(other)
      edit = WikiEdit.domain("classification").find_by!(topic_id: topic.id, kind: "group")
      post revert_topic_classification_review_path(topic), params: { edit_id: edit.id, lock_version: state.reload.lock_version, from: "triage" }
      expect(response).to redirect_to(topic_triage_path(topic))
      expect(flash[:notice]).to eq("Reverted")
      expect(FeatureGroupTopic.find_by(topic_id: topic.id).feature_group_id).to eq(feature.id)
    end

    it "does not revert a bug-domain edit" do
      state = classified
      bug = create(:wiki_edit, topic: topic, kind: "edit", diff: { "impact" => [ "a", "b" ] })
      post revert_topic_classification_review_path(topic), params: { edit_id: bug.id, lock_version: state.lock_version }
      expect(flash[:alert]).to eq("No such change")
    end
  end
end
