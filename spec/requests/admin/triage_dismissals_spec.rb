require "rails_helper"

RSpec.describe "Admin::TriageDismissals", type: :request do
  let(:topic) { create(:topic) }
  let(:other) { create(:topic) }
  let(:commit) { create(:commit) }

  def link_pair(a = topic, b = other)
    create(:triage_link, pair: [ a.id, b.id ].sort)
  end

  def commit_link(source = "triage", c = commit)
    CommitTopic.create!(commit: c, topic:, source:, confidence: 1.0)
  end

  it "redirects anonymous users and members and removes nothing" do
    link_pair
    commit_link

    [ nil, create(:user) ].each do |user|
      sign_in_as(user) if user
      post link_admin_triage_dismissals_path, params: { topic_id: topic.id, other_topic_id: other.id }
      expect(response).to redirect_to(root_path)
      post commit_admin_triage_dismissals_path, params: { topic_id: topic.id, commit_id: commit.id }
      expect(response).to redirect_to(root_path)
    end
    expect([ TriageLink.count, CommitTopic.count, TriageDismissal.count ]).to eq([ 1, 1, 0 ])
  end

  describe "as admin" do
    let(:admin) { create(:user, admin: true) }

    before { sign_in_as(admin) }

    describe "link" do
      it "removes the same-bug link for good and returns to the triage page" do
        link_pair

        post link_admin_triage_dismissals_path, params: { topic_id: other.id, other_topic_id: topic.id }

        expect(response).to redirect_to(topic_triage_path(other))
        expect(flash[:notice]).to be_present
        expect(TriageLink.count).to eq(0)
        expect(TriageDismissal.sole).to have_attributes(topic_id: [ topic.id, other.id ].min, other_topic_id: [ topic.id, other.id ].max,
                                                         dismissed_by_id: admin.id)
        expect(TriageLink.upsert_pair!(topic.id, other.id, evidence: "same_fix", source: "server")).to be_nil
      end

      it "alerts when the link is already removed" do
        link_pair
        post link_admin_triage_dismissals_path, params: { topic_id: topic.id, other_topic_id: other.id }
        post link_admin_triage_dismissals_path, params: { topic_id: topic.id, other_topic_id: other.id }

        expect(response).to redirect_to(topic_triage_path(topic))
        expect(flash[:alert]).to be_present
        expect(TriageDismissal.count).to eq(1)
      end

      it "refuses a thread against itself" do
        post link_admin_triage_dismissals_path, params: { topic_id: topic.id, other_topic_id: topic.id }

        expect(response).to redirect_to(topic_triage_path(topic))
        expect(flash[:alert]).to be_present
        expect(TriageDismissal.count).to eq(0)
      end

      it "acts on the final topics of merged threads" do
        merged = create(:topic, merged_into_topic_id: topic.id)
        link_pair

        post link_admin_triage_dismissals_path, params: { topic_id: merged.id, other_topic_id: other.id }

        expect(response).to redirect_to(topic_triage_path(topic))
        expect(TriageLink.count).to eq(0)
        expect(TriageDismissal.sole.slice(:topic_id, :other_topic_id).values.sort).to eq([ topic.id, other.id ].sort)
      end

      it "answers 404 for an unknown topic" do
        post link_admin_triage_dismissals_path, params: { topic_id: topic.id, other_topic_id: 0 }
        expect(response).to have_http_status(:not_found)
        post link_admin_triage_dismissals_path, params: { topic_id: 0, other_topic_id: other.id }
        expect(response).to have_http_status(:not_found)
        expect(TriageDismissal.count).to eq(0)
      end
    end

    describe "commit" do
      it "removes a triage commit link for good and returns to the triage page" do
        commit_link

        post commit_admin_triage_dismissals_path, params: { topic_id: topic.id, commit_id: commit.id }

        expect(response).to redirect_to(topic_triage_path(topic))
        expect(flash[:notice]).to be_present
        expect(CommitTopic.count).to eq(0)
        expect(TriageDismissal.sole).to have_attributes(topic_id: topic.id, commit_id: commit.id, dismissed_by_id: admin.id)
      end

      it "keeps a link that did not come from triage" do
        commit_link("trailer")

        post commit_admin_triage_dismissals_path, params: { topic_id: topic.id, commit_id: commit.id }

        expect(response).to redirect_to(topic_triage_path(topic))
        expect(flash[:alert]).to be_present
        expect(CommitTopic.sole.source).to eq("trailer")
        expect(TriageDismissal.count).to eq(0)
      end

      it "answers 404 for an unknown commit" do
        post commit_admin_triage_dismissals_path, params: { topic_id: topic.id, commit_id: 0 }
        expect(response).to have_http_status(:not_found)
      end
    end
  end

  it "logs link_remove for an admin dismissal" do
    sign_in_as(create(:user, admin: true))
    create(:bug_state, topic: topic)
    link_pair
    post link_admin_triage_dismissals_path, params: { topic_id: topic.id, other_topic_id: other.id }
    expect(WikiEdit.where(topic_id: topic.id, kind: "link_remove").sole.diff).to eq({ "other_topic_id" => other.id })
  end
end
