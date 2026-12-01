require "rails_helper"
require "open3"
require "tmpdir"

RSpec.describe "script/triage_one.rb" do
  let(:script) { Rails.root.join("script/triage_one.rb").to_s }
  let(:env) { { "LINEAGE_SERVER" => nil, "LINEAGE_API_TOKEN" => nil } }

  def run(*args, env: self.env)
    Open3.capture3(env, RbConfig.ruby, script, *args)
  end

  it "needs --topic" do
    _, err, status = run("--server", "http://127.0.0.1:9", "--token", "t")
    expect(status.exitstatus).to eq(2)
    expect(err).to include("--topic", "Usage")
  end

  it "needs a numeric topic" do
    _, err, status = run("--topic", "abc", "--server", "http://127.0.0.1:9", "--token", "t")
    expect(status.exitstatus).to eq(2)
    expect(err).to include("--topic")
  end

  it "needs a server" do
    _, err, status = run("--topic", "5", "--token", "t")
    expect(status.exitstatus).to eq(2)
    expect(err).to include("server")
  end

  it "needs a token" do
    _, err, status = run("--topic", "5", "--server", "http://127.0.0.1:9")
    expect(status.exitstatus).to eq(2)
    expect(err).to include("token")
  end

  describe "with the environment defaults" do
    around { |ex| Dir.mktmpdir("one") { |dir| @root = dir; ex.run } }

    let(:server_env) { { "LINEAGE_SERVER" => "http://127.0.0.1:9", "LINEAGE_API_TOKEN" => "t" } }

    it "gets past option checking and the box check to the login check" do
      FileUtils.mkdir_p([ File.join(@root, "repo.git"), File.join(@root, "inst") ])
      File.write(File.join(@root, "inst", "builds.json"), "{}")
      out, err, status = run("--topic", "5", "--root", @root, env: server_env)
      expect(status.exitstatus).to eq(1), err
      expect(out + err).to include("task triage-login")
    end

    it "stops at a box that is not built" do
      out, err, status = run("--topic", "5", "--root", @root, env: server_env)
      expect(status.exitstatus).to eq(1), err
      expect(out).to include("the triage box is not built: run task triage-refresh")
    end

    it "exits 2 with the usage without them" do
      _, err, status = run("--topic", "5", "--root", @root)
      expect(status.exitstatus).to eq(2)
      expect(err).to include("server missing", "Usage")
    end

    it "exits 2 with the message of a bad config value" do
      _, err, status = run("--topic", "5", "--server", "http://127.0.0.1:9", "--token", "t", "--effort", "nosuch", "--root", @root)
      expect(status.exitstatus).to eq(2)
      expect(err).to include("invalid value for effort")
    end
  end
end
