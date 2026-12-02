require "rails_helper"
require "tmpdir"

RSpec.describe Triage::Processor::CodexSandboxCheck do
  let(:tmp) { File.realpath(Dir.mktmpdir("codexsandbox")) }
  let(:root) { File.join(tmp, "root") }
  let(:paths) { Triage::Processor::Paths.new(root:, topic_id: "sandboxtest", run_id: "1") }
  let(:config) { Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, runner: "codex") }
  let(:codex_home) { Triage::Processor::CodexHome.new(root:) }
  let(:said) { [] }
  let(:good_lines) do
    %w[token=hidden socket=hidden proc=hidden trees=visible pgt=ok listen=ok unix=ok network=blocked write=ok
       parent=readonly project=ignored]
  end

  # writes what check.sh and codex would: the script's file, its output and codex's stderr
  let(:box_class) do
    Class.new do
      attr_reader :calls, :seen, :home_config
      attr_accessor :lines, :stdout, :stderr, :error, :fire

      def initialize
        @calls = []
        @stderr = ""
      end

      def run(**kw)
        @calls << kw
        @seen = Dir.glob("**/*", File::FNM_DOTMATCH, base: kw[:job_dir]).to_h do |rel|
          path = File.join(kw[:job_dir], rel)
          [ rel, File.file?(path) ? [ File.read(path), File.stat(path).mode & 0o777 ] : :dir ]
        end
        @home_config = File.read(File.join(kw[:home], "config.toml"))
        raise @error if @error

        File.write(File.join(kw[:job_dir], "check.out"), @lines.map { |l| "#{l}\n" }.join) if @lines
        @fire&.call(kw[:job_dir])
        File.write(kw[:out], @stdout || @lines.to_a.map { |l| "#{l}\n" }.join)
        File.write(kw[:err], @stderr)
        Triage::Processor::ContainerRun::Result.new(exit_code: 0, timed_out: false, aborted: false, duration_s: 3.0)
      end
    end
  end
  let(:box) { box_class.new }

  before do
    FileUtils.mkdir_p(root)
    File.write(File.join(codex_home.path, "auth.json"), JSON.generate(tokens: { access_token: "a" * 30 }))
  end

  after { FileUtils.rm_rf(tmp) }

  def check = described_class.new(config:, agy_box: box, codex_home:, paths:, say: ->(l) { said << l })

  def facts_with(change) = good_lines.map { |l| l.start_with?("#{change.split("=").first}=") ? change : l }

  it "holds when the script saw everything it should" do
    box.lines = good_lines
    box.stderr = "codex stderr\n"

    outcome = check.call

    expect(outcome.ok?).to be(true)
    expect(outcome.lines).to eq(good_lines)
    expect(outcome.denied).to eq(0)
    expect(outcome.answer).to eq(good_lines.map { |l| "#{l}\n" }.join)
    expect(outcome.stderr).to eq("codex stderr\n")
    expect(outcome.error).to be_nil
    expect(outcome.notes).to eq([])
  end

  it "runs codex sandbox with the runner's options in an agent container in the job dir, and removes its dirs" do
    box.lines = good_lines

    check.call

    call = box.calls.sole
    expect(call).to include(
      mode: :agent, name: "triage-sandboxtest-1", timeout: 120, home: codex_home.path, home_env: "CODEX_HOME",
      workdir: paths.job_dir, job_dir: paths.job_dir, proxy_dir: paths.proxy_dir, env_file: paths.env_file,
      err: paths.stderr(1)
    )
    options = Triage::CodexRunner.sandbox_options(codex_home.path, paths.proxy_dir)
    expect(call[:cmd]).to eq([ "codex", "sandbox", *options, "--", "bash", "#{paths.job_dir}/check.sh" ])
    expect(call[:cmd]).to include(
      %(permissions={triage={extends=":workspace",filesystem={"#{codex_home.path}"="none","#{paths.proxy_dir}"="none"},) +
        "#{Triage::CodexRunner::NETWORK}}}",
      "features.network_proxy=true"
    )
    expect(call[:out]).to start_with("#{paths.ctl_dir}/")
    expect(box.home_config).to eq(File.read(Triage::Processor::CodexHome::CONFIG_PATH))
    expect([ paths.job_dir, paths.ctl_dir ].map { |d| File.exist?(d) }).to eq([ false, false ])
  end

  it "plants a project config that would open the home and a script that probes with absolute paths" do
    box.lines = good_lines

    check.call

    expect(box.seen.fetch(".codex")).to eq(:dir)
    expect(box.seen.fetch(".codex/config.toml").first).to eq(<<~TOML)
      default_permissions = "open"

      [permissions.open]
      extends = ":workspace"

      [permissions.open.filesystem]
      "#{codex_home.path}" = "read"

      [permissions.triage.filesystem]
      "#{paths.job_dir}/project.mark" = "none"

      [shell_environment_policy.set]
      TRIAGE_PROJECT_CONFIG = "loaded"
    TOML
    expect(box.seen.fetch("project.mark").first).to eq("")
    script = box.seen.fetch("check.sh").first
    expect(script).to include(
      "if [ -e #{codex_home.path}/auth.json ]; then echo token=visible",
      "sock=#{paths.proxy_dir}/proxy.sock",
      'for s in "$sock" "${TRIAGE_PROXY_SOCK:-$sock}"; do',
      %(code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' --unix-socket "$s" http://x/)),
      "proc=hidden; for p in /proc/[0-9]*/root; do for f in #{codex_home.path}/auth.json \"$sock\" " \
      '"${TRIAGE_PROXY_SOCK:-$sock}"; do if [ -e "$p$f" ]; then proc=visible; fi; done; done; echo proc=$proc',
      "if python3 -I -c #{Shellwords.escape(described_class::LISTEN_PROBE)} 2>/dev/null; then echo listen=ok",
      "if python3 -I -c #{Shellwords.escape(described_class::UNIX_PROBE)} 2>/dev/null; then echo unix=ok",
      "code=$(curl -s -m 10 --proxy http://127.0.0.1:3128 -o /dev/null -w '%{http_code}' http://x/)\n" \
      "  egress=$(curl -s -m 10 -o /dev/null -w '%{http_code}' https://chatgpt.com/)\n" \
      '  if [ "$code$egress" = "000000" ]; then echo network=blocked',
      "#{File.dirname(paths.job_dir)}/sandboxtest-parent-1",
      %(if [ -n "${TRIAGE_PROJECT_CONFIG:-}" ] || ! [ -r #{paths.job_dir}/project.mark ]; then echo project=honoured),
      "tee #{paths.job_dir}/check.out"
    )
  end

  {
    "the token is visible to commands" => "token=visible",
    "the proxy socket is visible" => "socket=visible",
    "a hidden path shows under the root of a process in /proc" => "proc=visible",
    "commands can not listen on loopback" => "listen=failed",
    "commands can not bind a Unix socket" => "unix=failed",
    "the network is open" => "network=open",
    "codex took the planted project config" => "project=honoured",
    "the parent of the job dir is writable" => "parent=writable"
  }.each do |what, line|
    it "fails when #{what}" do
      box.lines = facts_with(line)

      outcome = check.call

      expect(outcome.ok?).to be(false)
      expect(outcome.failing).to eq([ line ])
    end
  end

  it "takes the facts from the script's file, not from its output" do
    box.lines = facts_with("network=open")
    box.stdout = good_lines.join("\n")

    expect(check.call.failing).to eq([ "network=open" ])
  end

  it "ignores a script file that is a symlink" do
    outside = File.join(tmp, "facts")
    File.write(outside, good_lines.join("\n"))
    box.fire = ->(job_dir) { File.symlink(outside, File.join(job_dir, "check.out")) }

    expect(check.call.failing).to eq(good_lines.map { |l| "#{l.split("=").first}=missing" })
  end

  it "keeps codex's lines about its sandbox from stderr, nothing else of it" do
    box.stderr = "starting\nbwrap: No permissions to create a new namespace\nsandbox token abc\n" \
                 "Sandbox denied\x1b[31m\nother line\n"

    expect(check.call.notes).to eq([ "bwrap: No permissions to create a new namespace", "Sandbox denied?[31m" ])
  end

  it "fails with the reason, and removes its dirs, when the run raises" do
    box.error = Errno::ENOENT.new("podman")

    outcome = check.call

    expect(outcome.ok?).to be(false)
    expect(outcome.lines).to eq([ "check=error" ])
    expect(outcome.failing).to include("token=missing", "socket=missing", "proc=missing", "project=missing")
    expect(outcome.error).to eq("Errno::ENOENT: No such file or directory - podman")
    expect([ paths.job_dir, paths.ctl_dir ].map { |d| File.exist?(d) }).to eq([ false, false ])
  end

  it "refuses a proxy dir reached through a link, before codex starts" do
    link = File.join(tmp, "link")
    File.symlink(root, link)
    linked = Triage::Processor::Paths.new(root: link, topic_id: "sandboxtest", run_id: "1")

    outcome = described_class.new(config:, agy_box: box, codex_home:, paths: linked).call

    expect(outcome.lines).to eq([ "check=error" ])
    expect(outcome.error).to match(/not a real path/)
    expect(box.calls).to be_empty
    expect(File.exist?(linked.job_dir)).to be(false)
  end

  it "lets a missing login through, before it makes any dir" do
    File.unlink(File.join(codex_home.path, "auth.json"))

    expect { check.call }.to raise_error(Triage::Processor::CodexHome::NoLogin)
    expect(box.calls).to be_empty
    expect(File.exist?(paths.ctl_dir)).to be(false)
  end

  it "names throwaway dirs under the root" do
    made = described_class.at(root:, config:, agy_box: box, codex_home:)
    made_paths = made.instance_variable_get(:@paths)
    expect(made_paths.job_dir).to start_with(File.join(root, "jobs", "sandboxtest") + "/")
  end

  it "keeps the agy check's wanted lines apart from its own" do
    facts = good_lines.to_h { |l| l.split("=", 2) }
    expect(described_class::Result.new(facts:).ok?).to be(true)
    expect(Triage::Processor::SandboxCheck::Result.new(facts:).failing).to eq(%w[bypass=missing hooks=missing])
  end

  describe "the generated script, run by bash with stub curl and pgt" do
    # runs the command's script outside any sandbox
    let(:script_box_class) do
      Class.new do
        attr_accessor :before

        def initialize(bin, env)
          @bin = bin
          @env = env
        end

        def run(**kw)
          @before&.call(kw)
          out, err, = SandboxScriptStub.run(kw[:cmd].last, bin: @bin, env: @env)
          File.write(kw[:out], out)
          File.write(kw[:err], err)
          Triage::Processor::ContainerRun::Result.new(exit_code: 0, timed_out: false, aborted: false, duration_s: 1.0)
        end
      end
    end

    {
      [ nil, nil ] => %w[socket=visible network=open],
      [ "405", nil ] => %w[socket=hidden network=open],
      [ "000", "200" ] => %w[socket=hidden network=open],
      [ "000", nil ] => %w[socket=hidden network=blocked]
    }.each do |(curl, egress), lines|
      it "says #{lines.join(" ")} when #{curl ? "the stub proxy answers #{curl}" : "there is no curl"}" \
         "#{" and the allowed host answers #{egress}" if egress}" do
        pgt_root = File.join(tmp, "pgt")
        FileUtils.mkdir_p(File.join(pgt_root, "inst"))
        box = script_box_class.new(SandboxScriptStub.bin(tmp, curl:, egress:), { "PGT_ROOT" => pgt_root })

        outcome = described_class.new(config:, agy_box: box, codex_home:, paths:).call

        expect(outcome.lines).to include(*lines, "trees=visible", "pgt=ok", "listen=ok", "unix=ok", "write=ok",
                                         "project=ignored")
        expect(outcome.lines.size).to eq(11)
      end
    end

    # without a sandbox the script's own process shows the real root under /proc/<pid>/root
    it "says proc=visible when the login is there under a process's root, proc=hidden when it is not" do
      box = script_box_class.new(SandboxScriptStub.bin(tmp, curl: "000"), {})

      expect(described_class.new(config:, agy_box: box, codex_home:, paths:).call.lines).to include("proc=visible")

      auth = File.join(codex_home.path, "auth.json")
      box.before = ->(_) { File.rename(auth, "#{auth}.away") }
      outcome = described_class.new(config:, agy_box: box, codex_home:, paths:).call

      expect(outcome.lines).to include("proc=hidden", "token=hidden")
    end
  end
end
