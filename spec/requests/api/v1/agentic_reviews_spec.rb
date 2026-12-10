require "rails_helper"

RSpec.describe "API v1 agentic reviews", type: :request do
  let(:owner) { create(:user, username: "carol") }
  let!(:feature) { create(:user_feature, user: owner, feature: "agentic_reviews") }
  let(:reviewer) { create(:agentic_reviewer, user: owner, category_colors: { "bug" => "red", "risky" => "orange", "nit" => "gray" }) }
  let(:auth) { { "Authorization" => "Bearer #{ApiToken.issue!(user: owner, name: 'bot', agentic_reviewer: reviewer).last}" } }
  let(:topic) { create(:topic) }
  let!(:v1) { create(:message, topic: topic, is_patch_submission: true, message_id: "<v1@example.org>", created_at: 3.days.ago) }
  let!(:reply) { create(:message, topic: topic, message_id: "<reply@example.org>", created_at: 2.days.ago) }
  let!(:v2) { create(:message, topic: topic, is_patch_submission: true, message_id: "<v2@example.org>", created_at: 1.day.ago) }
  let(:path) { "/api/v1/agentic_reviews" }
  let(:payload) do
    {
      rfc_message_id: "v1@example.org",
      url: "https://reviews.example.org/t/1/v/1",
      verdict: "Needs work",
      verdict_color: "orange",
      reviewed_at: "2026-12-01T10:00:00Z",
      counts: { bug: 1, nit: 2 },
      findings: [
        { id: "F1", category: "bug", text: "Off by one", url: "https://reviews.example.org/f/1" },
        { id: "F2", category: "nit", text: "Typo", status: "fixed" }
      ]
    }
  end

  def body
    JSON.parse(response.body)
  end

  def expect_error(status, code)
    expect(response).to have_http_status(status)
    expect(body.dig("error", "code")).to eq(code)
  end

  def put_review(fields = payload, headers: auth)
    put path, params: fields.is_a?(String) ? fields : fields.to_json, headers: headers.merge("Content-Type" => "application/json")
  end

  describe "PUT" do
    it "creates, then replaces the review" do
      put_review

      expect(response).to have_http_status(:created)
      review = body.fetch("review")
      expect(review.keys).to match_array(%w[id topic_id patchset_version latest color reviewed_at submitted_at edited_at url])
      expect(review).to include("topic_id" => topic.id, "patchset_version" => 1, "latest" => false, "color" => "red",
                                "edited_at" => nil, "url" => "http://www.example.com/topics/#{topic.id}")
      expect(Time.iso8601(review["reviewed_at"])).to eq(Time.utc(2026, 12, 1, 10))

      put_review(payload.merge(counts: {}, findings: []))

      expect(response).to have_http_status(:ok)
      expect(body.dig("review", "id")).to eq(review["id"])
      expect(body.dig("review", "edited_at")).to be_present
      expect(body.dig("review", "color")).to eq("orange")
    end

    it "marks the latest patchset" do
      put_review(payload.merge(rfc_message_id: "<v2@example.org>"))

      expect(response).to have_http_status(:created)
      expect(body["review"]).to include("patchset_version" => 2, "latest" => true)
    end

    it "refuses an unknown category" do
      put_review(payload.merge(counts: { weird: 1 }))

      expect_error(:unprocessable_content, "unknown_category")
      expect(body.dig("error", "message")).to include("weird")
      expect(AgenticReview.count).to eq(0)
    end

    it "refuses a message that is not a patchset" do
      put_review(payload.merge(rfc_message_id: "reply@example.org"))

      expect_error(:unprocessable_content, "not_a_patchset")
    end

    it "answers an unknown message with 404" do
      put_review(payload.merge(rfc_message_id: "nope@example.org"))

      expect_error(:not_found, "not_found")
    end

    it "refuses an invalid body" do
      put_review(payload.merge(findings: [ { fid: "F1", category: "bug", text: "x" } ]))
      expect_error(:unprocessable_content, "invalid_body")

      put_review("[]")
      expect_error(:unprocessable_content, "invalid_body")

      put_review(payload.except(:rfc_message_id))
      expect_error(:unprocessable_content, "invalid_body")
      expect(AgenticReview.count).to eq(0)
    end

    it "refuses a review an admin hid, and changes nothing" do
      put_review
      review = AgenticReview.last
      review.update!(hidden_at: Time.current)

      put_review(payload.merge(url: "https://reviews.example.org/other"))

      expect_error(:conflict, "hidden_by_admin")
      expect(review.reload.url).to eq("https://reviews.example.org/t/1/v/1")
    end

    it "refuses a disabled reviewer" do
      reviewer.update!(disabled_at: Time.current)
      put_review

      expect_error(:forbidden, "reviewer_disabled")
      expect(AgenticReview.count).to eq(0)
    end

    it "refuses a reviewer whose owner lost the feature" do
      feature.destroy!
      put_review

      expect_error(:forbidden, "reviewer_disabled")
    end

    it "takes JSON only" do
      put path, params: "rfc_message_id=v1@example.org", headers: auth.merge("Content-Type" => "text/plain")

      expect_error(:unsupported_media_type, "unsupported_media_type")
    end

    it "refuses a user token" do
      user_auth = { "Authorization" => "Bearer #{ApiToken.issue!(user: owner, name: 'laptop').last}" }
      put_review(headers: user_auth)

      expect_error(:forbidden, "wrong_token_scope")
      expect(AgenticReview.count).to eq(0)
    end

    it "needs a token" do
      put_review(headers: {})

      expect_error(:unauthorized, "token_required")
      expect(response.headers["WWW-Authenticate"]).to eq("Bearer")
    end
  end

  describe "GET" do
    it "gives the stored review with counts and findings" do
      put_review
      get path, params: { rfc_message_id: "<v1@example.org>" }, headers: auth

      expect(response).to have_http_status(:ok)
      review = body.fetch("review")
      expect(review).to include("verdict" => "Needs work", "verdict_color" => "orange", "counts" => { "bug" => 1, "nit" => 2 },
                                "patchset_version" => 1, "latest" => false,
                                "review_url" => "https://reviews.example.org/t/1/v/1", "hidden" => false,
                                "url" => "http://www.example.com/topics/#{review["topic_id"]}")
      expect(review["findings"]).to eq([
        { "id" => "F1", "category" => "bug", "text" => "Off by one", "url" => "https://reviews.example.org/f/1", "status" => "open" },
        { "id" => "F2", "category" => "nit", "text" => "Typo", "url" => nil, "status" => "fixed" }
      ])
    end

    it "marks an admin-hidden review" do
      put_review
      AgenticReview.last.update!(hidden_at: Time.current)
      get path, params: { rfc_message_id: "<v1@example.org>" }, headers: auth

      expect(body.fetch("review")).to include("hidden" => true)
    end

    it "does not give another reviewer's review" do
      other = create(:agentic_reviewer, user: owner, category_colors: { "bug" => "red", "nit" => "gray" })
      AgenticReviews::Submit.call(reviewer: other, payload: payload.deep_stringify_keys)
      get path, params: { rfc_message_id: "v1@example.org" }, headers: auth

      expect_error(:not_found, "not_found")
    end

    it "needs rfc_message_id" do
      get path, headers: auth

      expect_error(:bad_request, "invalid_parameter")
    end

    it "refuses a user token" do
      get path, params: { rfc_message_id: "v1@example.org" },
                headers: { "Authorization" => "Bearer #{ApiToken.issue!(user: owner, name: 'laptop').last}" }

      expect_error(:forbidden, "wrong_token_scope")
    end
  end

  describe "DELETE" do
    it "deletes the review, then it is gone" do
      put_review
      delete "#{path}?rfc_message_id=v1%40example.org", headers: auth

      expect(response).to have_http_status(:no_content)
      expect(AgenticReview.count).to eq(0)

      get path, params: { rfc_message_id: "v1@example.org" }, headers: auth
      expect_error(:not_found, "not_found")

      delete "#{path}?rfc_message_id=v1%40example.org", headers: auth
      expect_error(:not_found, "not_found")
    end

    it "refuses to delete a review an admin hid" do
      put_review
      AgenticReview.last.update!(hidden_at: Time.current)
      delete "#{path}?rfc_message_id=v1%40example.org", headers: auth

      expect_error(:conflict, "hidden_by_admin")
      expect(AgenticReview.count).to eq(1)
    end

    it "refuses a disabled reviewer" do
      put_review
      reviewer.update!(disabled_at: Time.current)
      delete "#{path}?rfc_message_id=v1%40example.org", headers: auth

      expect_error(:forbidden, "reviewer_disabled")
      expect(AgenticReview.count).to eq(1)
    end
  end
end
