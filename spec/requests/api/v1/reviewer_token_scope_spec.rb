require "rails_helper"

RSpec.describe "API v1 reviewer token scope", type: :request do
  let(:owner) { create(:user, username: "dave") }
  let(:reviewer) { create(:agentic_reviewer, user: owner) }
  let(:reviewer_auth) { { "Authorization" => "Bearer #{ApiToken.issue!(user: owner, name: 'bot', agentic_reviewer: reviewer).last}" } }
  let(:user_auth) { { "Authorization" => "Bearer #{ApiToken.issue!(user: owner, name: 'laptop').last}" } }
  let(:public_templates) { %w[/openapi.json /openapi.yaml /guide.md] }

  def error_code
    JSON.parse(response.body).dig("error", "code")
  end

  it "refuses a reviewer token on /me, and takes the owner's user token" do
    get "/api/v1/me", headers: reviewer_auth

    expect(response).to have_http_status(:forbidden)
    expect(error_code).to eq("wrong_token_scope")

    get "/api/v1/me", headers: user_auth

    expect(response).to have_http_status(:ok)
  end

  it "refuses a reviewer token on every operation outside agentic reviews" do
    operations = OpenapiHelper.operation_actions.keys.reject do |template, _|
      template == "/agentic_reviews" || public_templates.include?(template)
    end
    expect(operations.size).to be > 20

    operations.each do |template, verb|
      url = "/api/v1" + template.gsub("{email}", "a%40example.org").gsub(/\{\w+\}/, "1")
      headers = reviewer_auth.merge("Content-Type" => "application/json")
      process verb.to_sym, url, params: (verb == "get" || verb == "delete" ? nil : "{}"), headers: headers

      expect(response).to have_http_status(:forbidden), "#{verb.upcase} #{template}: #{response.status}"
      expect(error_code).to eq("wrong_token_scope"), "#{verb.upcase} #{template}"
    end
  end

  it "answers an unknown path with 404 for a reviewer token" do
    get "/api/v1/nope", headers: reviewer_auth

    expect(response).to have_http_status(:not_found)
  end
end
