require "rails_helper"
require "tmpdir"
require "timeout"

RSpec.describe Triage::Processor::AgyHome do
  let(:tmp) { Dir.mktmpdir }
  let(:root) { File.join(tmp, "root") }
  let(:settings) { Rails.root.join("config/triage/agy.settings.json") }
  let(:home) { described_class.new(root: root, settings: settings) }
  let(:master_token) { File.join(home.master, described_class::TOKEN) }

  def token_json(access: "ya29.fake-access-token-0123456789", refresh: "1//fake-refresh-token-0123456789", email: "bot@example.com")
    JSON.generate(
      token: { access_token: access, refresh_token: refresh, token_type: "Bearer", expiry: "2026-12-01T20:00:00Z", expires_in: 3599 },
      auth_method: "oauth", id_token_email: email
    )
  end

  def put_token(base, content)
    path = File.join(base, described_class::TOKEN)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    File.chmod(0o600, path)
    path
  end

  before do
    FileUtils.mkdir_p(root)
    put_token(home.master, token_json)
  end

  after { FileUtils.rm_rf(tmp) }

  describe "#ensure_login!" do
    it "passes for a valid login" do
      expect(home.ensure_login!).to be_truthy
    end

    it "raises for a missing file" do
      File.delete(master_token)
      expect { home.ensure_login! }.to raise_error(described_class::NoLogin, /task triage-login\z/)
    end

    it "raises a kind of the processor's NoLogin, a RuntimeError" do
      expect(described_class::NoLogin.ancestors).to include(Triage::Processor::NoLogin, RuntimeError)
      File.delete(master_token)
      expect { home.ensure_login! }.to raise_error(Triage::Processor::NoLogin)
    end

    [
      [ "an empty file", "" ],
      [ "non-JSON", "not json" ],
      [ "a JSON array", "[]" ],
      [ "a missing refresh token", '{"token":{"access_token":"x"}}' ],
      [ "an empty refresh token", '{"token":{"refresh_token":""}}' ]
    ].each do |name, content|
      it "raises for #{name}" do
        File.write(master_token, content)
        expect { home.ensure_login! }.to raise_error(described_class::NoLogin, /task triage-login\z/)
      end
    end

    it "raises for a symlink" do
      real = File.join(tmp, "real")
      File.write(real, token_json)
      File.delete(master_token)
      File.symlink(real, master_token)
      expect { home.ensure_login! }.to raise_error(described_class::NoLogin)
    end

    it "raises when a directory is a symlink" do
      other = File.join(tmp, "other")
      put_token(other, token_json)
      FileUtils.rm_rf(File.join(home.master, ".gemini"))
      File.symlink(File.join(other, ".gemini"), File.join(home.master, ".gemini"))
      expect { home.ensure_login! }.to raise_error(described_class::NoLogin)
    end

    it "does not put token values in messages or inspect" do
      File.write(master_token, '{"token":{"access_token":"ya29.fake-access-token-0123456789","refresh_token":""}} x')
      error = (home.ensure_login! rescue $!)
      expect(error).to be_a(described_class::NoLogin)
      expect(error.message + error.inspect).not_to include("fake-access-token")
    end
  end

  describe "#build_job_home" do
    let(:dir) { File.join(tmp, "job-home") }

    it "builds directories, token copy and settings" do
      expect(home.build_job_home(dir)).to eq(dir)
      %w[. .gemini .gemini/antigravity-cli].each do |d|
        expect(File.stat(File.join(dir, d)).mode & 0o777).to eq(0o700)
      end
      token = File.join(dir, described_class::TOKEN)
      expect(File.read(token)).to eq(File.read(master_token))
      expect(File.stat(token).mode & 0o777).to eq(0o600)
      settings_copy = File.join(dir, ".gemini/antigravity-cli/settings.json")
      expect(File.read(settings_copy)).to eq(File.read(settings))
      expect(JSON.parse(File.read(settings_copy))).to eq(
        "agentMode" => "accept-edits", "toolPermission" => "proceed-in-sandbox", "enableTerminalSandbox" => true,
        "allowNonWorkspaceAccess" => false
      )
      expect(File.stat(settings_copy).mode & 0o777).to eq(0o600)
    end

    it "copies a master token with non-ASCII bytes unchanged" do
      File.binwrite(master_token, token_json(email: "b\u00f6t@example.com"))
      home.build_job_home(dir)
      expect(File.binread(File.join(dir, described_class::TOKEN))).to eq(File.binread(master_token))
    end

    it "replaces an older dir" do
      home.build_job_home(dir)
      File.write(File.join(dir, "left"), "x")
      home.build_job_home(dir)
      expect(File.exist?(File.join(dir, "left"))).to be(false)
      expect(File.exist?(File.join(dir, described_class::TOKEN))).to be(true)
    end

    it "raises without a login" do
      File.delete(master_token)
      expect { home.build_job_home(dir) }.to raise_error(described_class::NoLogin)
      expect(File.exist?(dir)).to be(false)
    end
  end

  describe "#secrets" do
    let(:dir) { File.join(tmp, "job-home") }

    it "lists the master's values" do
      expect(home.secrets).to contain_exactly("ya29.fake-access-token-0123456789", "1//fake-refresh-token-0123456789")
    end

    it "lists four values with a job dir" do
      put_token(dir, token_json(access: "ya29.job-access-token-0123456789", refresh: "1//job-refresh-token-0123456789"))
      expect(home.secrets(dir).size).to eq(4)
    end

    it "skips short values and duplicates" do
      put_token(dir, token_json(access: "short", refresh: "1//fake-refresh-token-0123456789"))
      expect(home.secrets(dir)).to contain_exactly("ya29.fake-access-token-0123456789", "1//fake-refresh-token-0123456789")
    end

    it "ignores a symlinked job token" do
      path = put_token(dir, token_json(access: "ya29.job-access-token-0123456789"))
      File.delete(path)
      File.symlink(master_token, path)
      expect(home.secrets(dir).size).to eq(2)
    end

    it "ignores a symlinked .gemini in the job home" do
      other = File.join(tmp, "other")
      put_token(other, token_json(access: "ya29.job-access-token-0123456789"))
      FileUtils.mkdir_p(dir)
      File.symlink(File.join(other, ".gemini"), File.join(dir, ".gemini"))
      expect(home.secrets(dir).size).to eq(2)
    end

    it "ignores a job token over 65536 bytes" do
      put_token(dir, token_json + (" " * 70_000))
      expect(home.secrets(dir).size).to eq(2)
    end

    it "ignores a FIFO job token" do
      path = File.join(dir, described_class::TOKEN)
      FileUtils.mkdir_p(File.dirname(path))
      File.mkfifo(path)
      expect(home.secrets(dir).size).to eq(2)
    end

    it "returns no FIFO job values within a second" do
      path = File.join(dir, described_class::TOKEN)
      FileUtils.mkdir_p(File.dirname(path))
      File.mkfifo(path)
      Timeout.timeout(3) { expect(home.secrets(dir).size).to eq(2) }
    end

    it "drops spaces, invalid encodings and oversized values" do
      put_token(dir, token_json(access: " " * 20, refresh: "1//fake-refresh-token-0123456789"))
      expect(home.secrets(dir)).to contain_exactly("ya29.fake-access-token-0123456789", "1//fake-refresh-token-0123456789")
      File.binwrite(File.join(dir, described_class::TOKEN), token_json(access: "ya29.bad-\u00fe-token-0123456789").b.sub("\xC3\xBE".b, "\xFE".b))
      expect(home.secrets(dir).size).to eq(2)
      File.write(File.join(dir, described_class::TOKEN), token_json(access: "a" * 5000))
      expect(home.secrets(dir).size).to eq(2)
    end

    it "returns only the job's values with a missing master" do
      File.delete(master_token)
      put_token(dir, token_json(access: "ya29.job-access-token-0123456789", refresh: "1//job-refresh-token-0123456789"))
      expect(home.secrets(dir)).to contain_exactly("ya29.job-access-token-0123456789", "1//job-refresh-token-0123456789")
    end

    it "returns nothing for an invalid master without a dir" do
      File.write(master_token, "junk")
      expect(home.secrets).to eq([])
    end
  end

  describe "#renew_job_token" do
    let(:dir) { File.join(tmp, "job-home") }
    let(:job_token) { File.join(dir, described_class::TOKEN) }
    let(:stale) { token_json(access: "ya29.stale-access-token-0123456789", refresh: "1//stale-refresh-token-0123456789") }

    before do
      home.build_job_home(dir)
      File.write(job_token, stale)
      File.write(File.join(dir, ".gemini", "antigravity-cli", "conversation"), "kept")
    end

    it "replaces the job token with the master's bytes, mode 0600, and keeps the rest of the home" do
      expect(home.renew_job_token(dir)).to be(true)
      expect(File.binread(job_token)).to eq(File.binread(master_token))
      expect(File.stat(job_token).mode & 0o777).to eq(0o600)
      expect(File.read(File.join(dir, ".gemini", "antigravity-cli", "conversation"))).to eq("kept")
    end

    it "replaces a symlinked token without writing through it" do
      outside = File.join(tmp, "outside")
      File.write(outside, "keep")
      File.delete(job_token)
      File.symlink(outside, job_token)
      expect(home.renew_job_token(dir)).to be(true)
      expect(File.lstat(job_token).file?).to be(true)
      expect(File.binread(job_token)).to eq(File.binread(master_token))
      expect(File.read(outside)).to eq("keep")
    end

    it "refuses a symlinked directory" do
      cli = File.join(dir, ".gemini", "antigravity-cli")
      outside = File.join(tmp, "outside-cli")
      File.rename(cli, outside)
      File.symlink(outside, cli)
      expect(home.renew_job_token(dir)).to be(false)
      expect(File.read(File.join(outside, "antigravity-oauth-token"))).to eq(stale)
    end

    it "refuses a symlinked job home" do
      link = File.join(tmp, "home-link")
      File.symlink(dir, link)
      expect(home.renew_job_token(link)).to be(false)
      expect(File.read(job_token)).to eq(stale)
    end

    it "returns false and leaves the job token alone for an invalid master" do
      File.write(master_token, "not json")
      expect(home.renew_job_token(dir)).to be(false)
      expect(File.read(job_token)).to eq(stale)
    end

    it "returns false for a missing job home" do
      expect(home.renew_job_token(File.join(tmp, "nowhere"))).to be(false)
    end
  end

  describe "the master" do
    let(:dir) { File.join(tmp, "job-home") }

    it "is never written from a job home" do
      before = File.read(master_token)
      put_token(dir, token_json(access: "ya29.new-access-token-0123456789"))
      home.secrets(dir)
      expect(home).not_to respond_to(:copy_back)
      expect(File.read(master_token)).to eq(before)
    end
  end

  it "has no conversation of its own to forget: it lives in the job home" do
    before = Dir.glob("**/*", File::FNM_DOTMATCH, base: tmp).sort
    expect(home.forget_conversation("01a2337b-8573-7982-8347-e98dd135061d")).to eq([])
    expect(Dir.glob("**/*", File::FNM_DOTMATCH, base: tmp).sort).to eq(before)
  end
end
