require "rails_helper"

RSpec.describe "Topic classification dialog", type: :request do
  let(:topic) { create(:topic, title: "Add pg_upgrade hints") }
  let(:category) { create(:feature_group, category: true, name: "Replication") }
  let(:area) { create(:feature_group, area: true, parent: category, name: "pg_upgrade") }
  let(:feature) { create(:feature_group, parent: area, name: "pg_upgrade of slots") }
  let(:user) { create(:user) }

  before { Classify::Setup.call! }

  def classification_get(path = topic_classification_path(topic))
    get path, headers: { "Turbo-Frame" => "topic-classification-modal" }
  end

  describe "guest" do
    it "sees classification and no form" do
      state = create(:classification_state, topic: topic, kind: "feature", size: "minor", enhancement: true)
      FeatureGroupTopic.create!(topic: topic, feature_group: feature, source: "seed")
      create(:wiki_edit, domain: "classification", topic: topic, kind: "edit", diff: { "size" => [ "major", "minor" ] })

      classification_get

      body = response.body
      expect(response).to have_http_status(:ok)
      expect(body).to include("topic-classification-modal", "feature", "minor", "pg_upgrade", "pg_upgrade of slots")
      expect(body).to include("LLM classification", "not checked yet", "changed size major -&gt; minor")
      expect(body).not_to include("Agree as is", "Revert", "<form")
      expect(state.reload).to be_present
    end

    it "redirects a direct visit to the topic page" do
      get topic_classification_path(topic)
      expect(response).to redirect_to(topic_path(topic, classification: "open"))
    end

    it "shows an empty dialog for an unclassified thread" do
      classification_get
      expect(response.body).to include("Not classified yet")
      expect(response.body).not_to include("<form")
    end
  end

  describe "member" do
    before { sign_in_as(user) }

    it "shows the form with size controls and a human-first save button" do
      classification_get
      body = response.body
      expect(body).to include("classification[kind]", "classification[size]", "classification[enhancement]", "classification[not_a_bug]")
      expect(body).to include("Save")
      expect(body).not_to include("Agree as is")
    end

    it "shows agree, llm_differs notice and revert" do
      run = create(:classification_run, topic: topic, kind: "bug", not_a_bug: false)
      state = create(:classification_state, topic: topic, classification_run: run, kind: "feature", size: "minor", enhancement: false, human: true, llm_differs: true)
      edit = create(:wiki_edit, domain: "classification", topic: topic, kind: "edit", diff: { "size" => [ "major", "minor" ] })
      classification_get
      expect(response.body).to include("Agree as is", "Take LLM values", "Revert", state.lock_version.to_s)
      expect(edit).to be_persisted
    end
  end

  describe "sidebar and auto open" do
    it "shows the block with a summary on the topic page without a state" do
      get topic_path(topic)
      expect(response.body).to include("Classification", topic_classification_path(topic))
    end

    it "summarises the state" do
      create(:classification_state, topic: topic, kind: "feature", size: "moderate", enhancement: true)
      FeatureGroupTopic.create!(topic: topic, feature_group: feature, source: "seed")
      get topic_path(topic)
      expect(response.body).to include("feature, moderate, improvement - pg_upgrade &gt; pg_upgrade of slots")
    end

    it "dialog opens from ?classification=open" do
      get topic_path(topic, classification: "open")
      expect(response.body).to match(/data-modal-auto-open-value="true"[^>]*data-modal-src-value="#{Regexp.escape(topic_classification_path(topic))}|data-modal-src-value="#{Regexp.escape(topic_classification_path(topic))}"[^>]*data-modal-auto-open-value="true"/)
    end

    it "does not auto open without the param" do
      get topic_path(topic)
      expect(response.body).not_to include('data-modal-auto-open-value="true"')
    end
  end
end
