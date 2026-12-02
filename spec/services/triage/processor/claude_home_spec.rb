require "rails_helper"

RSpec.describe Triage::Processor::ClaudeHome do
  let(:root) { Dir.mktmpdir("claudehome") }
  let(:home) { described_class.new(root: root) }
  let(:access) { "sk-ant-oat01-" + "a" * 95 }
  let(:refresh) { "sk-ant-ort01-" + "b" * 95 }
  let(:id) { "11111111-2222-3333-4444-555555555555" }
  let(:other) { "99999999-2222-3333-4444-555555555555" }

  after { FileUtils.rm_rf(root) }

  def write_creds(data)
    File.binwrite(File.join(home.path, ".credentials.json"), data.is_a?(String) ? data : JSON.generate(data))
  end

  def good_creds
    { "claudeAiOauth" => { "accessToken" => access, "refreshToken" => refresh, "expiresAt" => 1, "scopes" => [ "x" ] } }
  end

  def touch(*parts)
    file = File.join(home.path, *parts)
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "x")
    file
  end

  it "creates the home 0700 at its real path" do
    expect(home.path).to eq(File.realpath(File.join(root, "claude-home")))
    expect(File.stat(home.path).mode & 0o777).to eq(0o700)
  end

  it "has the neutral NoLogin base" do
    expect(described_class::NoLogin.ancestors).to include(Triage::Processor::NoLogin)
  end

  it "logs in through the CLI with its environment" do
    expect(described_class::CLI_ENV).to eq(
      %w[DISABLE_AUTOUPDATER=1 DISABLE_TELEMETRY=1 DISABLE_ERROR_REPORTING=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
         ENABLE_CLAUDEAI_MCP_SERVERS=false CLAUDE_CODE_DISABLE_BUNDLED_SKILLS=1 CLAUDE_CODE_DISABLE_AUTO_MEMORY=1]
    )
    expect(home.login_argv).to eq([ "env", *described_class::CLI_ENV, "claude", "auth", "login" ])
  end

  it "needs no per job setup beyond the login" do
    write_creds(good_creds)
    expect(home.build_job_home("/x")).to be true
    expect(home.renew_job_token("/x")).to be true
  end

  describe "#ensure_login!" do
    it "fails when the file is missing" do
      expect { home.ensure_login! }.to raise_error(described_class::NoLogin, /task triage-login/)
    end

    it "fails on a link, a large file, bad json and missing token" do
      real = File.join(root, "elsewhere.json")
      File.write(real, JSON.generate(good_creds))
      File.symlink(real, File.join(home.path, ".credentials.json"))
      expect { home.ensure_login! }.to raise_error(described_class::NoLogin, /task triage-login/)
      File.unlink(File.join(home.path, ".credentials.json"))
      [ " " * 66_000, "nope", "[]", "{}", '{"claudeAiOauth":{}}', '{"claudeAiOauth":{"accessToken":""}}', '{"claudeAiOauth":[]}' ].each do |bad|
        write_creds(bad)
        expect { home.ensure_login! }.to raise_error(described_class::NoLogin, /task triage-login/)
      end
    end

    it "passes with a token" do
      write_creds(good_creds)
      expect(home.ensure_login!).to be true
    end
  end

  describe "#secrets" do
    it "returns the access and refresh tokens" do
      write_creds(good_creds)
      expect(home.secrets).to eq([ access, refresh ])
    end

    it "is empty for a bad file" do
      expect(home.secrets).to eq([])
      write_creds("nope")
      expect(home.secrets).to eq([])
    end

    it "skips values that are not secrets" do
      write_creds({ "claudeAiOauth" => { "accessToken" => access, "refreshToken" => "short" } })
      expect(home.secrets).to eq([ access ])
    end
  end

  describe "#forget_conversation" do
    it "removes the conversation's entries and keeps the rest" do
      transcript = touch("projects", "-a-b", "#{id}.jsonl")
      subdir = touch("projects", "-a-b", id, "x")
      env = touch("session-env", id, "f")
      keep = [ touch("projects", "-a-b", "#{other}.jsonl"), touch(".credentials.json"), touch(".claude.json") ]
      removed = home.forget_conversation(id)
      expect(removed).to match_array([ transcript, File.dirname(subdir), File.dirname(env) ])
      removed.each { |path| expect(File.exist?(path)).to be false }
      keep.each { |path| expect(File.exist?(path)).to be true }
    end

    it "removes a project dir left empty" do
      transcript = touch("projects", "-c", "#{id}.jsonl")
      expect(home.forget_conversation(id)).to eq([ transcript ])
      expect(File.exist?(File.join(home.path, "projects", "-c"))).to be false
      expect(File.directory?(File.join(home.path, "projects"))).to be true
    end

    it "keeps an empty project dir it removed nothing from" do
      transcript = touch("projects", "-c", "#{id}.jsonl")
      peer = File.join(home.path, "projects", "-peer")
      FileUtils.mkdir_p(peer)
      expect(home.forget_conversation(id)).to eq([ transcript ])
      expect(File.directory?(peer)).to be true
    end

    it "unlinks a link and keeps its target" do
      target = File.join(root, "target")
      File.write(target, "x")
      FileUtils.mkdir_p(File.join(home.path, "projects", "-a-b"))
      link = File.join(home.path, "projects", "-a-b", "#{id}.jsonl")
      File.symlink(target, link)
      expect(home.forget_conversation(id)).to eq([ link ])
      expect(File.symlink?(link)).to be false
      expect(File.read(target)).to eq("x")
    end

    it "does not enter a projects link" do
      elsewhere = File.join(root, "elsewhere")
      FileUtils.mkdir_p(File.join(elsewhere, "-a"))
      file = File.join(elsewhere, "-a", "#{id}.jsonl")
      File.write(file, "x")
      File.symlink(elsewhere, File.join(home.path, "projects"))
      expect(home.forget_conversation(id)).to eq([])
      expect(File.exist?(file)).to be true
    end

    it "does not enter a project dir that is a link" do
      elsewhere = File.join(root, "elsewhere")
      FileUtils.mkdir_p(elsewhere)
      file = File.join(elsewhere, "#{id}.jsonl")
      File.write(file, "x")
      FileUtils.mkdir_p(File.join(home.path, "projects"))
      File.symlink(elsewhere, File.join(home.path, "projects", "-a"))
      expect(home.forget_conversation(id)).to eq([])
      expect(File.exist?(file)).to be true
    end

    it "ignores ids that are not session ids" do
      keep = touch("projects", "-a-b", "x.jsonl")
      touch("x")
      [ "../x", "x", nil ].each { |bad| expect(home.forget_conversation(bad)).to eq([]) }
      expect(File.exist?(keep)).to be true
      expect(File.exist?(File.join(home.path, "x"))).to be true
    end
  end

  describe "limits" do
    let(:file) { home.limits_file }
    let(:five) { { "utilization" => 0.4, "resetsAt" => 1_796_600_000, "status" => "allowed" } }
    let(:info) do
      { "rateLimitType" => "seven_day", "utilization" => 0.91, "resetsAt" => 1_796_619_600, "status" => "allowed_warning",
        "unifiedWindows" => { "seven_day" => { "utilization" => 0.91, "resetsAt" => 1_796_619_600, "status" => "allowed_warning" },
                              "five_hour" => five } }
    end

    def entry(util, reset, status) = { "utilization" => util, "resets_at" => reset, "status" => status }

    it "lives in ctl" do
      expect(file).to eq(File.join(root, "ctl", "claude-limits.json"))
    end

    it "stores every window" do
      expect(home.record_limits([ info ])).to be(true)
      expect(home.limits).to eq("seven_day" => entry(0.91, 1_796_619_600, "allowed_warning"),
                                "five_hour" => entry(0.4, 1_796_600_000, "allowed"))
      expect(File.stat(file).mode & 0o777).to eq(0o600)
    end

    it "keeps every bucket recorded from 8 threads" do
      types = Array.new(8) { |i| "bucket_#{i}" }
      threads = types.map do |type|
        Thread.new { home.record_limits([ { "rateLimitType" => type, "utilization" => 0.1, "resetsAt" => 1_796_600_000, "status" => "allowed" } ]) }
      end
      threads.each(&:join)
      expect(home.limits.keys).to match_array(types)
    end

    it "keeps windows missing from later events" do
      home.record_limits([ info ])
      home.record_limits([ { "rateLimitType" => "seven_day", "utilization" => 0.95, "resetsAt" => 1_796_619_600, "status" => "allowed_warning" } ])
      expect(home.limits["five_hour"]).to eq(entry(0.4, 1_796_600_000, "allowed"))
      expect(home.limits["seven_day"]["utilization"]).to eq(0.95)
    end

    it "lets the later info win within a call" do
      early = { "rateLimitType" => "five_hour", "utilization" => 0.1, "resetsAt" => 1_796_600_000, "status" => "allowed" }
      late = early.merge("utilization" => 0.7)
      home.record_limits([ early, late ])
      expect(home.limits["five_hour"]["utilization"]).to eq(0.7)
    end

    it "skips a String utilization unless rejected" do
      home.record_limits([ { "rateLimitType" => "five_hour", "utilization" => "0.5", "resetsAt" => 1_796_600_000, "status" => "allowed" },
                           { "rateLimitType" => "seven_day", "utilization" => "x", "resetsAt" => 1_796_600_000, "status" => "rejected" } ])
      expect(home.limits).to eq("seven_day" => entry(nil, 1_796_600_000, "rejected"))
    end

    it "skips a resets_at that is not an Integer" do
      home.record_limits([ { "rateLimitType" => "five_hour", "utilization" => 0.5, "resetsAt" => "1796600000", "status" => "allowed" },
                           { "rateLimitType" => "seven_day", "utilization" => 0.5, "resetsAt" => 1.5, "status" => "allowed" } ])
      expect(home.limits).to eq({})
    end

    it "skips a non-finite utilization without raising" do
      raw = '{"rateLimitType":"five_hour","utilization":1e999,"resetsAt":1796600000,"status":"allowed"}'
      expect(home.record_limits([ JSON.parse(raw) ])).to be(true)
      expect(home.limits).to eq({})
    end

    it "ignores non-Hash entries and an empty list" do
      home.record_limits([ info ])
      before = File.read(file)
      expect(home.record_limits([ "x", nil, 3 ])).to be(true)
      expect(home.record_limits([])).to be(true)
      expect(File.read(file)).to eq(before)
    end

    it "replaces a symlink at the file's name" do
      FileUtils.mkdir_p(File.dirname(file))
      target = File.join(root, "target")
      File.write(target, "keep")
      File.symlink(target, file)
      expect(home.record_limits([ info ])).to be(true)
      expect(File.read(target)).to eq("keep")
      expect(File.symlink?(file)).to be(false)
      expect(home.limits.keys).to contain_exactly("seven_day", "five_hour")
    end

    it "returns false instead of raising on a write error" do
      FileUtils.mkdir_p(File.dirname(file))
      FileUtils.chmod(0o500, File.dirname(file))
      skip "root can write anywhere" if Process.uid.zero?
      expect(home.record_limits([ info ])).to be(false)
    ensure
      FileUtils.chmod(0o700, File.dirname(file))
    end

    it "reads {} for a symlink, an oversized file and broken JSON" do
      FileUtils.mkdir_p(File.dirname(file))
      target = File.join(root, "target.json")
      File.write(target, JSON.generate("five_hour" => entry(0.1, 1, "allowed")))
      File.symlink(target, file)
      expect(home.limits).to eq({})
      File.delete(file)
      File.write(file, " " * 65_537)
      expect(home.limits).to eq({})
      File.write(file, "{nope")
      expect(home.limits).to eq({})
    end
  end
end
