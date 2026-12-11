require "rails_helper"
require "open3"
require "tmpdir"

RSpec.describe "script/triage_one.rb" do
  let(:script) { Rails.root.join("script/triage_one.rb").to_s }
  # CI turns on eager load, which doubles the boot of each run: one example keeps it
  let(:env) { { "LINEAGE_SERVER" => nil, "LINEAGE_API_TOKEN" => nil, "TRIAGE_RUNNER" => nil, "CI" => nil } }

  def run(*args, env: self.env)
    Open3.capture3(env, RbConfig.ruby, script, *args)
  end

  it "needs --topic" do
    _, err, status = run("--server", "http://127.0.0.1:9", "--token", "t")
    expect(status.exitstatus).to eq(2)
    expect(err).to include("--topic", "Usage")
  end

  it "gets to the login check of the runner from the config, TRIAGE_RUNNER or --runner, eager loaded" do
    Dir.mktmpdir("one") do |root|
      FileUtils.mkdir_p([ File.join(root, "repo.git"), File.join(root, "inst") ])
      File.write(File.join(root, "inst", "builds.json"), "{}")
      server_env = { "LINEAGE_SERVER" => "http://127.0.0.1:9", "LINEAGE_API_TOKEN" => "t", "TRIAGE_RUNNER" => nil, "CI" => nil }
      agy_env = server_env.merge("TRIAGE_RUNNER" => "agy")
      {
        [ server_env.merge("CI" => "1") ] => "codex login auth.json is missing",
        [ agy_env ] => "agy login token is missing",
        [ agy_env, "--runner", "claude" ] => "claude login .credentials.json is missing"
      }.each do |(env, *args), message|
        out, err, status = run("--topic", "5", "--root", root, *args, env:)
        expect(status.exitstatus).to eq(1), err
        expect(out + err).to include("#{message}, run: task triage-login")
      end
    end
  end
end
