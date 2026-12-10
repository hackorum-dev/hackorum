require "rails_helper"

RSpec.describe "Agentic review moderation", type: :request do
  let(:admin) { create(:user, admin: true) }
  let(:reviewer) { create(:agentic_reviewer) }
  let(:review) { create(:agentic_review, agentic_reviewer: reviewer) }
  let(:topic) { review.message.topic }

  context "as non-admin" do
    before { sign_in_as(create(:user)) }

    it "404s hide" do
      post hide_agentic_review_path(review)
      expect(response).to have_http_status(:not_found)
      expect(review.reload.hidden_at).to be_nil
    end

    it "404s disable" do
      post disable_agentic_reviewer_path(reviewer)
      expect(response).to have_http_status(:not_found)
      expect(reviewer.reload.disabled_at).to be_nil
    end

    it "404s unhide" do
      review.update!(hidden_at: Time.current)
      post unhide_agentic_review_path(review)
      expect(response).to have_http_status(:not_found)
      expect(review.reload.hidden_at).to be_present
    end

    it "404s enable" do
      reviewer.update!(disabled_at: Time.current)
      post enable_agentic_reviewer_path(reviewer)
      expect(response).to have_http_status(:not_found)
      expect(reviewer.reload.disabled_at).to be_present
    end
  end

  it "404s for anonymous" do
    post hide_agentic_review_path(review)
    expect(response).to have_http_status(:not_found)
  end

  context "as admin" do
    before { sign_in_as(admin) }

    it "hides and unhides a review" do
      post hide_agentic_review_path(review)
      expect(response).to redirect_to(topic_path(topic))
      expect(review.reload.hidden_at).to be_present
      expect(review.hidden_by).to eq(admin)

      post unhide_agentic_review_path(review)
      expect(response).to redirect_to(topic_path(topic))
      expect(review.reload.hidden_at).to be_nil
      expect(review.hidden_by).to be_nil
    end

    it "disables and enables a reviewer" do
      post disable_agentic_reviewer_path(reviewer), headers: { "HTTP_REFERER" => topic_path(topic) }
      expect(response).to redirect_to(topic_path(topic))
      expect(reviewer.reload.disabled_at).to be_present

      post enable_agentic_reviewer_path(reviewer)
      expect(response).to redirect_to(root_path)
      expect(reviewer.reload.disabled_at).to be_nil
    end
  end
end
