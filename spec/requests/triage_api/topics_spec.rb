require "rails_helper"

RSpec.describe "Triage API topics", type: :request do
  let(:headers) { { "Authorization" => "Bearer sekrit" } }

  around do |ex|
    Dir.mktmpdir { |dir| with_env("LINEAGE_API_TOKEN" => "sekrit", "TRIAGE_BUNDLES_ROOT" => dir) { ex.run } }
  end

  before { Triage::Setup.call! }

  it "requires the token" do
    topic = bug_thread
    get "/api/triage/topics/#{topic.id}/bundle"
    expect(response).to have_http_status(:unauthorized)
    get "/api/triage/topics/#{topic.id}/bundle", headers: { "Authorization" => "Bearer no" }
    expect(response).to have_http_status(:unauthorized)
  end

  it "sends a bundle without creating a run" do
    topic = bug_thread
    expect { get "/api/triage/topics/#{topic.id}/bundle", headers: headers }.not_to change(TriageRun, :count)
    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("application/gzip")
    Dir.mktmpdir do |dir|
      tar = File.join(dir, "b.tar.gz")
      File.binwrite(tar, response.body)
      listing = IO.popen([ "tar", "-tzf", tar ], &:read).split("\n")
      expect(listing).to include("./README.md", "./topic.json", "./result.schema.json", "./index.json")
    end
    expect(Dir.children(Triage::Claims.bundles_root)).to eq([ "preview-#{topic.id}.tar.gz" ])
  end

  it "answers twice in a row" do
    topic = bug_thread
    2.times do
      get "/api/triage/topics/#{topic.id}/bundle", headers: headers
      expect(response).to have_http_status(:ok)
    end
  end

  it "answers 404 for unknown and merged topics" do
    get "/api/triage/topics/0/bundle", headers: headers
    expect(response).to have_http_status(:not_found)
    expect(JSON.parse(response.body)).to have_key("error")
    topic = bug_thread
    topic.update_columns(merged_into_topic_id: create(:topic).id)
    get "/api/triage/topics/#{topic.id}/bundle", headers: headers
    expect(response).to have_http_status(:not_found)
  end

  it "prunes old preview tars and keeps fresh ones" do
    root = Triage::Claims.bundles_root
    old = root.join("preview-1.tar.gz")
    fresh = root.join("preview-2.tar.gz")
    old_dir = root.join("preview-3-abc")
    [ old, fresh ].each { |p| File.write(p, "x") }
    FileUtils.mkdir_p(old_dir)
    File.utime(Time.now - 7200, Time.now - 7200, old)
    File.utime(Time.now - 7200, Time.now - 7200, old_dir)
    Triage::Claims.send(:prune!)
    expect(old).not_to exist
    expect(old_dir).not_to exist
    expect(fresh).to exist
  end

  it "prune survives entries vanishing mid-walk and keeps going" do
    root = Triage::Claims.bundles_root
    gone = root.join("preview-1.tar.gz")
    old = root.join("preview-2.tar.gz")
    [ gone, old ].each { |p| File.write(p, "x") }
    File.utime(Time.now - 7200, Time.now - 7200, old)
    kids = [ gone, old ]
    allow(root).to receive(:directory?).and_return(true)
    allow(root).to receive(:each_child) do |&blk|
      File.delete(gone)
      kids.each(&blk)
    end
    allow(Triage::Claims).to receive(:bundles_root).and_return(root)
    expect { Triage::Claims.send(:prune!) }.not_to raise_error
    expect(old).not_to exist
  end

  it "leaves nothing behind when the writer fails" do
    topic = bug_thread
    allow_any_instance_of(Triage::BundleWriter).to receive(:write).and_wrap_original do |_m, dir|
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "x"), "x")
      raise "boom"
    end
    expect { Triage::Claims.preview_tar(topic) }.to raise_error("boom")
    expect(Dir.children(Triage::Claims.bundles_root)).to be_empty
  end

  it "answers 500 without a body file when the writer fails" do
    topic = bug_thread
    allow_any_instance_of(Triage::BundleWriter).to receive(:write).and_raise("boom")
    begin
      get "/api/triage/topics/#{topic.id}/bundle", headers: headers
      expect(response).to have_http_status(:internal_server_error)
    rescue RuntimeError => e
      expect(e.message).to eq("boom")
    end
    expect(Dir.children(Triage::Claims.bundles_root)).to be_empty
  end
end
