require "rails_helper"

RSpec.describe Triage::Processor::CodexHome do
  let(:root) { Dir.mktmpdir("codexhome") }
  let(:home) { described_class.new(root: root) }
  let(:access) { "acc-" + "a" * 30 }
  let(:refresh) { "ref-" + "b" * 30 }
  let(:idt) { "idt-" + "c" * 30 }

  after { FileUtils.rm_rf(root) }

  def write_auth(data)
    File.binwrite(File.join(home.path, "auth.json"), data.is_a?(String) ? data : JSON.generate(data))
  end

  def good_auth
    { "tokens" => { "access_token" => access, "refresh_token" => refresh, "id_token" => idt } }
  end

  it "creates the home 0700 at its real path" do
    expect(home.path).to eq(File.realpath(File.join(root, "codex-home")))
    expect(File.stat(home.path).mode & 0o777).to eq(0o700)
  end

  it "has the neutral NoLogin base" do
    expect(described_class::NoLogin.ancestors).to include(Triage::Processor::NoLogin)
  end

  it "uses the codex login command" do
    expect(home.login_argv).to eq(%w[codex login --device-auth])
  end

  describe "#ensure_login!" do
    it "fails when auth.json is missing" do
      expect { home.ensure_login! }.to raise_error(described_class::NoLogin, /triage-login/)
    end

    it "fails on bad json, wrong shape and no credentials" do
      [ "nope", "[]", "{}", '{"tokens":{"access_token":""}}', '{"tokens":[]}' ].each do |bad|
        write_auth(bad)
        expect { home.ensure_login! }.to raise_error(described_class::NoLogin)
      end
    end

    it "fails on invalid utf-8 and oversized files" do
      write_auth("{\"a\":\"\xff\"}".b)
      expect { home.ensure_login! }.to raise_error(described_class::NoLogin)
      write_auth(" " * 70_000)
      expect { home.ensure_login! }.to raise_error(described_class::NoLogin, /too large/)
    end

    it "accepts tokens or an api key" do
      write_auth(good_auth)
      expect(home.ensure_login!).to be true
      write_auth({ "OPENAI_API_KEY" => "sk-" + "k" * 30 })
      expect(home.ensure_login!).to be true
    end

    it "refuses a symlinked auth.json" do
      real = File.join(root, "elsewhere.json")
      File.write(real, JSON.generate(good_auth))
      File.symlink(real, File.join(home.path, "auth.json"))
      expect { home.ensure_login! }.to raise_error(described_class::NoLogin, /regular file/)
    end

    it "refuses a directory as auth.json" do
      Dir.mkdir(File.join(home.path, "auth.json"))
      expect { home.ensure_login! }.to raise_error(described_class::NoLogin)
    end
  end

  describe "#secrets" do
    it "returns printable token values and the api key" do
      write_auth(good_auth.merge("OPENAI_API_KEY" => "sk-" + "k" * 30))
      expect(home.secrets).to contain_exactly(access, refresh, idt, "sk-" + "k" * 30)
    end

    it "skips short, non-printable, non-ascii and non-string values" do
      write_auth({ "tokens" => { "access_token" => access, "refresh_token" => "short", "id_token" => "a b" + "c" * 30 },
                   "OPENAI_API_KEY" => 12_345 })
      expect(home.secrets).to eq([ access ])
    end

    it "keeps the api key when tokens is not a hash" do
      [ "x", [] ].each do |tokens|
        write_auth({ "tokens" => tokens, "OPENAI_API_KEY" => "sk-" + "k" * 30 })
        expect(home.secrets).to eq([ "sk-" + "k" * 30 ])
      end
    end

    it "is empty without a usable login" do
      expect(home.secrets).to eq([])
      write_auth("junk")
      expect(home.secrets).to eq([])
    end
  end

  describe "#write_config!" do
    let(:template) { File.join(root, "template.toml") }
    let(:home) { described_class.new(root: root, config: template) }
    let(:target) { File.join(home.path, "config.toml") }

    before { File.write(template, "approval_policy = \"never\"\n") }

    it "writes once and rewrites on change" do
      expect(home.write_config!).to be true
      expect(File.read(target)).to eq("approval_policy = \"never\"\n")
      expect(File.stat(target).mode & 0o777).to eq(0o600)
      expect(home.write_config!).to be false
      File.write(template, "x = 1\n")
      expect(home.write_config!).to be true
      expect(File.read(target)).to eq("x = 1\n")
    end

    it "writes the config from 2 threads at once" do
      3.times do |round|
        File.write(template, "round = #{round}\n")
        threads = Array.new(2) { Thread.new { 10.times { home.write_config! } } }
        expect { threads.each(&:join) }.not_to raise_error
        expect(File.read(target)).to eq(File.read(template))
      end
    end

    it "repairs a tampered or symlinked config without following it" do
      victim = File.join(root, "victim")
      File.write(victim, "keep")
      File.symlink(victim, target)
      expect(home.write_config!).to be true
      expect(File.read(victim)).to eq("keep")
      expect(File.lstat(target)).to be_file
    end

    it "ships a config with the static keys and every feature a job must not have off" do
      body = File.read(described_class::CONFIG_PATH)
      expect(body).to include('approval_policy = "never"', 'web_search = "disabled"')
      expect(body).to match(/\[analytics\]\nenabled = false/)
      features = body[/^\[features\]\n(.*?)(?=^\[|\z)/m, 1]
      off = %w[plugins remote_plugin skill_search multi_agent view_image apps hooks browser_use browser_use_external
               browser_use_full_cdp_access computer_use image_generation shell_snapshot skill_mcp_dependency_install
               tool_suggest plugin_sharing daemon_auto_start]
      off.each { |k| expect(features).to match(/^#{k} = false$/) }
      expect(features.lines.grep(/=/).map { |l| l[/\A\w+/] }).to match_array(off)
    end
  end

  describe "sessions" do
    let(:thread) { "01a2337b-8573-7982-8347-e98dd135061d" }
    let(:other) { "01a2337c-0000-7000-8000-000000000000" }
    let(:now) { Time.utc(2026, 12, 1, 10) }

    def session(day, id, mtime: now, name: nil)
      dir = File.join(home.path, "sessions", day)
      FileUtils.mkdir_p(dir)
      path = File.join(dir, name || "rollout-#{day.tr("/", "-")}T10-00-00-#{id}.jsonl")
      File.write(path, "{}\n")
      File.utime(mtime, mtime, path)
      path
    end

    describe "#newest_session" do
      it "is nil without sessions" do
        expect(home.newest_session).to be_nil
      end

      it "takes the newest day, then the file written last" do
        session("2026/11/30", other, mtime: now + 3600)
        session("2026/12/01", other, mtime: now - 60, name: "rollout-a.jsonl")
        newest = session("2026/12/01", thread)
        expect(home.newest_session).to eq(newest)
      end

      it "skips links and other names" do
        target = session("2026/11/30", other)
        File.symlink(target, File.join(home.path, "sessions", "2026", "11", "30", "rollout-link.jsonl"))
        session("2026/12/01", other, name: "notes.jsonl")
        expect(home.newest_session).to eq(target)
      end
    end

    describe "#forget_conversation" do
      it "removes the session files of the thread from every day, but the newest of all" do
        older = session("2026/11/30", thread, mtime: now - 86_400)
        mine = session("2026/12/01", thread, mtime: now - 60)
        newest = session("2026/12/01", other)

        expect(home.forget_conversation(thread)).to contain_exactly(older, mine)
        expect([ older, mine, newest ].map { |f| File.exist?(f) }).to eq([ false, false, true ])
      end

      def listed = File.read(home.forget_list).lines.map(&:chomp)

      it "keeps the thread's file while it is the newest of all, and removes it at a later call" do
        older = session("2026/11/30", thread, mtime: now - 86_400)
        own = session("2026/12/01", thread)

        expect(home.forget_conversation(thread)).to eq([ older ])
        expect(File.exist?(own)).to be true
        expect(listed).to eq([ thread ])
        expect(File.lstat(home.forget_list)).to be_file
        expect(File.stat(home.forget_list).mode & 0o777).to eq(0o600)

        next_one = session("2026/12/01", other, mtime: now + 60)

        expect(home.forget_conversation(other)).to eq([ own ])
        expect([ own, next_one ].map { |f| File.exist?(f) }).to eq([ false, true ])
        expect(listed).to eq([ other ])
        expect(Dir.children(File.dirname(home.forget_list)) - [ ".codex-forget.lock" ]).to eq([ "codex-forget" ])
      end

      it "keeps every thread of concurrent forgets listed until its file goes" do
        ids = Array.new(8) { |i| format("01a2337b-0000-7000-8000-%012d", i) }
        ids.each_with_index { |id, i| session("2026/11/#{format("%02d", i + 1)}", id, mtime: now - 86_400 * (8 - i)) }
        ids.each { |id| session("2026/11/30", id, mtime: now - 3600, name: "rollout-x-#{id}.jsonl") if id != ids[0] }
        newest = session("2026/12/01", ids[0], mtime: now)
        threads = ids.map { |id| Thread.new { home.forget_conversation(id) } }
        expect { threads.each(&:join) }.not_to raise_error
        expect(File.exist?(newest)).to be true
        expect(Dir.glob(File.join(home.path, "sessions", "**", "*.jsonl")).select { |f| ids[1..].any? { |id| f.end_with?("-#{id}.jsonl") } }).to be_empty
        expect(listed).to eq([ ids[0] ])
      end

      it "drops a listed thread whose files are gone" do
        FileUtils.mkdir_p(File.join(root, "ctl"))
        File.write(home.forget_list, "#{other}\n")
        own = session("2026/12/01", thread)

        expect(home.forget_conversation(thread)).to eq([])
        expect(File.exist?(own)).to be true
        expect(listed).to eq([ thread ])
      end

      it "ignores list lines that are no thread id" do
        older = session("2026/11/30", other, mtime: now - 86_400)
        session("2026/12/01", thread)
        FileUtils.mkdir_p(File.join(root, "ctl"))
        garbage = [ "*", "../x", "#{other} x", "\xff\xfe", "", other.upcase.tr("A", "Z"), other ]
        File.binwrite(home.forget_list, garbage.join("\n") + "\n")

        expect(home.forget_conversation(thread)).to eq([ older ])
        expect(listed).to eq([ thread ])
      end

      it "never follows the list through a link, and replaces the link" do
        older = session("2026/11/30", other, mtime: now - 86_400)
        session("2026/12/01", thread)
        target = File.join(root, "outside-list")
        File.write(target, "#{other}\n")
        FileUtils.mkdir_p(File.join(root, "ctl"))
        File.symlink(target, home.forget_list)

        expect(home.forget_conversation(thread)).to eq([])
        expect(File.exist?(older)).to be true
        expect(File.lstat(home.forget_list)).to be_file
        expect(listed).to eq([ thread ])
        expect(File.read(target)).to eq("#{other}\n")
      end

      it "reads no ids from a directory at the list's name and does not write into it" do
        older = session("2026/11/30", other, mtime: now - 86_400)
        session("2026/12/01", thread)
        FileUtils.mkdir_p(File.join(home.forget_list, other))

        expect { home.forget_conversation(thread) }.to raise_error(SystemCallError)
        expect(File.exist?(older)).to be true
        expect(Dir.children(home.forget_list)).to eq([ other ])
      end

      it "removes regular files only and follows no link" do
        outside = File.join(root, "outside")
        FileUtils.mkdir_p(File.join(outside, "01"))
        File.write(File.join(outside, "01", "rollout-x-#{thread}.jsonl"), "keep")
        File.write(File.join(outside, "rollout-y-#{thread}.jsonl"), "keep")
        session("2026/12/01", other)
        day = File.join(home.path, "sessions", "2026", "11")
        FileUtils.mkdir_p(day)
        File.symlink(File.join(outside, "01"), File.join(day, "30"))
        File.symlink(File.join(outside, "rollout-y-#{thread}.jsonl"),
                     File.join(home.path, "sessions", "2026", "12", "01", "rollout-z-#{thread}.jsonl"))
        Dir.mkdir(File.join(home.path, "sessions", "2026", "12", "01", "rollout-d-#{thread}.jsonl"))

        expect(home.forget_conversation(thread)).to eq([])
        expect(File.read(File.join(outside, "01", "rollout-x-#{thread}.jsonl"))).to eq("keep")
        expect(File.read(File.join(outside, "rollout-y-#{thread}.jsonl"))).to eq("keep")
        expect(File.symlink?(File.join(home.path, "sessions", "2026", "12", "01", "rollout-z-#{thread}.jsonl"))).to be true
      end

      it "takes nothing for an id that is not a UUID" do
        session("2026/11/30", "*", mtime: now - 86_400)
        session("2026/12/01", other)
        [ "*", "../x", "", nil, "conv-0001", "#{thread}\n" ].each do |bad|
          expect(home.forget_conversation(bad)).to eq([]), bad.inspect
        end
        expect(Dir.glob(File.join(home.path, "sessions", "**", "*.jsonl")).size).to eq(2)
      end

      it "does nothing without a sessions dir, or with a link there" do
        expect(home.forget_conversation(thread)).to eq([])
        elsewhere = File.join(root, "elsewhere")
        FileUtils.mkdir_p(File.join(elsewhere, "2026", "12", "01"))
        File.write(File.join(elsewhere, "2026", "12", "01", "rollout-a-#{thread}.jsonl"), "keep")
        File.write(File.join(elsewhere, "2026", "12", "01", "rollout-b-#{other}.jsonl"), "keep")
        File.symlink(elsewhere, File.join(home.path, "sessions"))
        expect(home.forget_conversation(thread)).to eq([])
        expect(File.exist?(File.join(elsewhere, "2026", "12", "01", "rollout-a-#{thread}.jsonl"))).to be true
      end
    end
  end

  describe "job methods" do
    let(:job_path) { File.join(root, "jobs", "j1", "home") }
    let(:home) { described_class.new(root: root) }

    it "check the login, write the config and never touch the job path" do
      write_auth(good_auth)
      expect(home.build_job_home(job_path)).to be_truthy
      expect(home.renew_job_token(job_path)).to be true
      expect(home.secrets(job_path)).to include(access)
      expect(File.exist?(File.join(root, "jobs"))).to be false
      expect(File.exist?(File.join(home.path, "config.toml"))).to be true
    end

    it "raise NoLogin without a login" do
      expect { home.build_job_home(job_path) }.to raise_error(Triage::Processor::NoLogin)
      expect { home.renew_job_token(job_path) }.to raise_error(Triage::Processor::NoLogin)
      expect(home.secrets(job_path)).to eq([])
      expect(File.exist?(File.join(root, "jobs"))).to be false
    end
  end
end
