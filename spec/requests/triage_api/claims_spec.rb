require "rails_helper"

RSpec.describe "Triage API claims", type: :request do
  let(:headers) { { "Authorization" => "Bearer sekrit" } }
  let(:json_headers) { headers.merge("CONTENT_TYPE" => "application/json") }

  around do |ex|
    Dir.mktmpdir { |dir| with_env("LINEAGE_API_TOKEN" => "sekrit", "TRIAGE_BUNDLES_ROOT" => dir) { ex.run } }
  end

  before { Triage::Setup.call! }

  def upload(body, name = "result.json")
    file = Tempfile.new([ "up", File.extname(name) ])
    file.write(body)
    file.close
    Rack::Test::UploadedFile.new(file.path, "application/octet-stream")
  end

  def claim!(**params)
    post api_triage_claims_path, params: { worker: "box", **params }.to_json, headers: json_headers
    TriageRun.find(JSON.parse(response.body)["run_id"])
  end

  def result_params(**extra)
    { exit_code: 0, model: "m", result: upload(JSON.dump(triage_result)),
      files: {
        "test.json" => upload(JSON.dump("kind" => "regress", "module" => "t", "tests" => [ "t" ])),
        "test.patch" => upload("diff --git a/x b/x\n"),
        "matrix.json" => upload(JSON.dump(triage_matrix)),
        "logs/17-debug.txt" => upload("log")
      } }.merge(extra)
  end

  it "requires the token" do
    post api_triage_claims_path, params: { worker: "box" }.to_json, headers: json_headers.except("Authorization")
    expect(response).to have_http_status(:unauthorized)
    post api_triage_claims_path, params: { worker: "box" }.to_json, headers: json_headers.merge("Authorization" => "Bearer no")
    expect(response).to have_http_status(:unauthorized)
  end

  it "answers 404 without a configured token" do
    with_env("LINEAGE_API_TOKEN" => nil) do
      post api_triage_claims_path, params: { worker: "box" }.to_json, headers: json_headers
      expect(response).to have_http_status(:not_found)
    end
  end

  it "claims a thread" do
    topic = bug_thread
    post api_triage_claims_path, params: { worker: "box" }.to_json, headers: json_headers
    expect(response).to have_http_status(:created)
    expect(JSON.parse(response.body)).to include(
      "topic_id" => topic.id, "mode" => "first", "prompt_version" => Triage::BundleWriter.prompt_version
    )
  end

  it "answers 204 on an empty queue" do
    post api_triage_claims_path, params: { worker: "box" }.to_json, headers: json_headers
    expect(response).to have_http_status(:no_content)
  end

  it "answers 400 without a worker" do
    post api_triage_claims_path, params: {}.to_json, headers: json_headers
    expect(response).to have_http_status(:bad_request)
  end

  it "answers 422 for an unknown phase" do
    post api_triage_claims_path, params: { worker: "box", phases: [ "nope" ] }.to_json, headers: json_headers
    expect(response).to have_http_status(:unprocessable_content)
    expect(JSON.parse(response.body)["error"]).to include("nope")
  end

  it "answers 503 before setup ran" do
    GlobalTag.find_by!(name: Triage::TAGS.first).update_column(:retired_at, Time.current)
    post api_triage_claims_path, params: { worker: "box" }.to_json, headers: json_headers
    expect(response).to have_http_status(:service_unavailable)
  end

  it "answers 404 for an unknown run" do
    get bundle_api_triage_claim_path(0), headers: headers
    expect(response).to have_http_status(:not_found)
  end

  it "serves the bundle" do
    bug_thread
    run = claim!
    get bundle_api_triage_claim_path(run), headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("application/gzip")
    tar = File.join(ENV["TRIAGE_BUNDLES_ROOT"], "b.tar.gz")
    File.binwrite(tar, response.body)
    expect(`tar -tzf #{tar}`).to include("./README.md")
  end

  it "heartbeats a claimed run" do
    bug_thread
    run = claim!
    post heartbeat_api_triage_claim_path(run), headers: headers
    expect(response).to have_http_status(:no_content)
  end

  it "answers 409 for a heartbeat on a finished run" do
    bug_thread
    run = claim!
    run.finish!(status: "failed", failure_kind: "agent", error: "x")
    post heartbeat_api_triage_claim_path(run), headers: headers
    expect(response).to have_http_status(:conflict)
  end

  it "ingests a result with its files" do
    bug_thread
    run = claim!
    post result_api_triage_claim_path(run), params: result_params, headers: headers
    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)).to include("status" => "done", "held" => nil)
    expect(run.reload.status).to eq("done")
    expect(TriageFile.where(triage_run_id: run.id).pluck(:name))
      .to match_array(%w[test.json test.patch matrix.json logs/17-debug.txt])
  end

  it "answers 409 for a second result" do
    bug_thread
    run = claim!
    post result_api_triage_claim_path(run), params: result_params, headers: headers
    post result_api_triage_claim_path(run), params: result_params, headers: headers
    expect(response).to have_http_status(:conflict)
  end

  it "fails a result with a bad upload name as schema" do
    bug_thread
    run = claim!
    params = result_params.merge(files: { "../evil" => upload("x") })
    post result_api_triage_claim_path(run), params: params, headers: headers
    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)).to include("status" => "failed", "failure_kind" => "schema")
    expect(TriageFile.where(triage_run_id: run.id)).to be_empty
  end

  it "accepts a result without files when there is no test" do
    bug_thread
    run = claim!
    post result_api_triage_claim_path(run),
         params: { exit_code: 0, result: upload(JSON.dump(triage_result("test" => nil))) }, headers: headers
    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)).to include("status" => "done")
  end

  it "records agent failures and timeouts" do
    bug_thread
    run = claim!
    post result_api_triage_claim_path(run), params: { exit_code: 1, error_message: "boom" }, headers: headers
    expect(JSON.parse(response.body)).to include("status" => "failed", "failure_kind" => "agent")

    bug_thread
    other = claim!
    post result_api_triage_claim_path(other), params: { exit_code: 0, timed_out: "true" }, headers: headers
    expect(JSON.parse(response.body)).to include("status" => "timeout")
  end

  it "releases a claim" do
    bug_thread
    run = claim!
    delete api_triage_claim_path(run), headers: headers
    expect(response).to have_http_status(:no_content)
    expect(TriageRun.exists?(run.id)).to be(false)
  end
end
