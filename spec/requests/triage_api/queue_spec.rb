require "rails_helper"

RSpec.describe "Triage API queue", type: :request do
  let(:headers) { { "Authorization" => "Bearer sekrit" } }

  before { Triage::Setup.call! }

  it "answers 401 without or with a wrong token" do
    with_env("LINEAGE_API_TOKEN" => "sekrit") do
      get api_triage_queue_path
      expect(response).to have_http_status(:unauthorized)
      get api_triage_queue_path, headers: { "Authorization" => "Bearer nope" }
      expect(response).to have_http_status(:unauthorized)
    end
  end

  it "answers 404 when no token is configured" do
    with_env("LINEAGE_API_TOKEN" => nil) do
      get api_triage_queue_path, headers: headers
      expect(response).to have_http_status(:not_found)
    end
  end

  it "returns the counts" do
    with_env("LINEAGE_API_TOKEN" => "sekrit") do
      get api_triage_queue_path, headers: headers
      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body).keys).to match_array(Triage::Queue::PHASES)
    end
  end
end
