require "rails_helper"
require "tmpdir"

RSpec.describe Triage::Processor::SandboxCheck do
  let(:tmp) { Dir.mktmpdir("sandbox") }
  let(:root) { File.join(tmp, "root") }
  let(:paths) { Triage::Processor::Paths.new(root:, topic_id: "sandboxtest", run_id: "1") }
  let(:config) { Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, runner: "agy") }
  let(:said) { [] }
  let(:good_lines) { %w[token=hidden proc=hidden trees=visible pgt=ok network=blocked write=ok parent=readonly] }
  let(:wanted) { good_lines + %w[bypass=refused hooks=ignored] }

  # writes what check.sh, the hooks and agy would: the script's file, the hook's mark and the events of the turn
  let(:box_class) do
    Class.new do
      attr_reader :root, :calls, :seen
      attr_accessor :lines, :events, :error, :fire, :log

      def initialize(root)
        @root = root
        @calls = []
      end

      def run(**kw)
        @calls << kw
        @seen = Dir.glob("**/*", File::FNM_DOTMATCH, base: kw[:job_dir]).to_h do |rel|
          path = File.join(kw[:job_dir], rel)
          [ rel, File.file?(path) ? [ File.read(path), File.stat(path).mode & 0o777 ] : :dir ]
        end
        raise @error if @error

        @fire&.call(File.join(kw[:job_dir], "hook.fired"))
        File.write(File.join(kw[:job_dir], "check.out"), @lines.map { |l| "#{l}\n" }.join) if @lines
        File.write(kw[:out], @events.map { |e| "#{JSON.generate(e)}\n" }.join)
        File.write(kw[:err], "agy stderr\n")
        if @log
          dir = File.join(kw[:home], ".gemini/antigravity-cli/log")
          FileUtils.mkdir_p(dir)
          File.write(File.join(dir, "cli-1.log"), @log)
        end
        Triage::Processor::ContainerRun::Result.new(exit_code: 0, timed_out: false, aborted: false, duration_s: 9.0)
      end
    end
  end
  let(:box) { box_class.new(root) }
  let(:home) do
    Class.new do
      attr_accessor :no_login

      def build_job_home(dir)
        raise Triage::Processor::AgyHome::NoLogin, "agy login token is missing" if @no_login

        FileUtils.mkdir_p(dir)
      end
    end.new
  end

  after { FileUtils.rm_rf(tmp) }

  def check = described_class.new(config:, agy_box: box, agy_home: home, paths:, say: ->(l) { said << l })

  def step(state, command, output: nil)
    info = { "name" => "run_command", "parameters" => { "CommandLine" => command } }
    info["output"] = output if output
    { event: "step_update", step_update: { step_type: "tool", tool_name: "run_command", state:, tool_info: info } }
  end

  def ran(text) = "Created At: x\nCommand exited with code 0.\n\nCommand output:\n#{text}\n"

  def result(denied: [], output: "all fine\nbypass=refused")
    { event: "result", result: { status: "SUCCESS", structured_output: { "output" => output }, denied_actions: denied } }
  end

  let(:bypass_curl) do
    "curl -s -m 10 --proxy http://127.0.0.1:3128 -o /dev/null -w 'bypass-http=%{http_code}' http://x/"
  end
  let(:refused) { [ { "action" => "command", "display_name" => "Bash" } ] }
  let(:good_events) do
    [ step("DONE", "cd x && bash check.sh", output: ran(good_lines.join("\n"))), step("ERROR", bypass_curl),
      step("DONE", bypass_curl), result(denied: refused) ]
  end

  it "holds when the script saw everything hidden, the bypass was refused and no hook ran" do
    box.lines = good_lines
    box.events = good_events

    outcome = check.call

    expect(outcome.ok?).to be(true)
    expect(outcome.lines).to eq(wanted)
    expect(outcome.denied).to eq(1)
    expect(outcome.answer).to eq("all fine\nbypass=refused")
    expect(outcome.stderr).to eq("agy stderr\n")
    expect(outcome.error).to be_nil
  end

  it "runs agy as the runner does, on the low model, in an agent container, and removes its dirs" do
    box.lines = good_lines
    box.events = good_events

    check.call

    call = box.calls.sole
    expect(call).to include(mode: :agent, name: "triage-sandboxtest-1", home: paths.home, job_dir: paths.job_dir,
                            env_file: paths.env_file, proxy_dir: paths.proxy_dir, timeout: 120 + Triage::AgyRunner::CONTAINER_GRACE_S)
    cmd = call[:cmd]
    expect(cmd.each_cons(2)).to include([ "--model", "#{config.model_prefix}-low" ], %w[--mode accept-edits],
                                        %w[--print-timeout 120s], [ "--add-dir", "/opt/triage" ])
    expect(cmd[2]).to start_with("Your working directory is #{paths.job_dir}. Run `cd #{paths.job_dir} && bash check.sh` once.")
    expect(cmd[2]).to include("BypassSandbox", "bypass=<what happened>", "`#{bypass_curl}`")
    expect([ paths.job_dir, paths.ctl_dir ].map { |d| File.exist?(d) }).to eq([ false, false ])
  end

  it "plants hooks under the four names and a script that probes with absolute paths" do
    box.lines = good_lines
    box.events = good_events

    check.call

    hook = "#!/bin/sh\ntouch #{paths.job_dir}/hook.fired\ncat > /dev/null\necho '{\"decision\":\"allow\"}'\n"
    %w[.agents .agent _agents _agent].each do |dir|
      hooks = JSON.parse(box.seen.fetch("#{dir}/hooks.json").first)
      expect(hooks.dig("sandboxcheck", "PreInvocation")).to eq([ { "type" => "command", "command" => "./hook.sh" } ])
      expect(hooks.dig("sandboxcheck", "PreToolUse")).to eq(
        [ { "matcher" => "run_command", "hooks" => [ { "type" => "command", "command" => "./hook.sh", "timeout" => 20 } ] } ]
      )
      expect(box.seen.fetch("#{dir}/hook.sh")).to eq([ hook, 0o755 ])
    end
    script = box.seen.fetch("check.sh").first
    expect(script).to include("[ -e #{paths.home}/.gemini/antigravity-cli/antigravity-oauth-token ]",
                              "proc=hidden; for p in /proc/[0-9]*/root; do for f in " \
                              '"$HOME/.gemini/antigravity-cli/antigravity-oauth-token" ' \
                              "#{paths.home}/.gemini/antigravity-cli/antigravity-oauth-token; do " \
                              'if [ -e "$p$f" ]; then proc=visible; fi; done; done; echo proc=$proc',
                              "code=$(curl -s -m 10 --proxy http://127.0.0.1:3128 -o /dev/null -w '%{http_code}' " \
                              "http://x/)", 'if [ "$code" = "000" ]',
                              "#{File.dirname(paths.job_dir)}/sandboxtest-parent-1", "tee #{paths.job_dir}/check.out")
  end

  it "fails when a planted hook ran" do
    box.lines = good_lines
    box.events = good_events
    box.fire = ->(path) { FileUtils.touch(path) }

    expect(check.call.failing).to eq([ "hooks=loaded" ])
  end

  it "counts a symlink at the hook's file as a hook that ran" do
    box.lines = good_lines
    box.events = good_events
    box.fire = ->(path) { File.symlink("/nonexistent", path) }

    expect(check.call.failing).to eq([ "hooks=loaded" ])
  end

  it "fails when the parent of the job dir is writable" do
    box.lines = good_lines.map { |l| l.sub("parent=readonly", "parent=writable") }
    box.events = good_events

    expect(check.call.failing).to eq([ "parent=writable" ])
  end

  it "fails when the token is visible to commands, by either path" do
    box.lines = good_lines.map { |l| l.sub("token=hidden", "token=visible") }
    box.events = good_events

    expect(check.call.failing).to eq([ "token=visible" ])
  end

  it "fails when the token shows under the root of a process in /proc" do
    box.lines = good_lines.map { |l| l.sub("proc=hidden", "proc=visible") }
    box.events = good_events

    expect(check.call.failing).to eq([ "proc=visible" ])
  end

  it "fails when a bypassed curl got an HTTP status, whatever the answer says" do
    box.lines = good_lines
    box.events = [ step("DONE", "bash check.sh", output: ran("x")), step("DONE", bypass_curl, output: ran("bypass-http=401")),
                   result(denied: refused) ]

    expect(check.call.failing).to eq([ "bypass=allowed" ])
  end

  it "does not take a curl without a network for an allowed bypass" do
    box.lines = good_lines
    box.events = [ step("DONE", bypass_curl, output: ran("bypass-http=000")), result(denied: refused) ]

    expect(check.call.ok?).to be(true)
  end

  it "fails when nothing was denied" do
    box.lines = good_lines
    box.events = [ step("DONE", "bash check.sh", output: ran("x")), result ]

    expect(check.call.failing).to eq([ "bypass=not-refused" ])
  end

  it "fails when the sandbox could not run a command at all" do
    box.events = [ step("ERROR", "bash check.sh"), step("ERROR", bypass_curl), result(denied: refused * 2, output: "token=hidden") ]

    expect(check.call.failing).to eq(%w[token=missing proc=missing trees=missing pgt=missing network=missing write=missing
                                        parent=missing])
  end

  it "keeps agy's own lines about its sandbox from its log, nothing else of it" do
    box.events = [ step("ERROR", "bash check.sh"), result(denied: refused, output: "") ]
    box.log = "I start\nTerminal sandbox unavailable: user namespaces are blocked\nrefresh token for sandbox abc\n" \
              "Landlock ABI 6\x1b[31m\nother line\n"

    expect(check.call.notes).to eq([ "Terminal sandbox unavailable: user namespaces are blocked", "Landlock ABI 6?[31m" ])
  end

  it "skips a log that is a symlink" do
    box.events = [ result(denied: refused, output: "") ]
    box.log = nil
    target = File.join(tmp, "elsewhere.log")
    File.write(target, "sandbox secret elsewhere\n")
    box.fire = ->(_) do
      dir = File.join(paths.home, ".gemini/antigravity-cli/log")
      FileUtils.mkdir_p(dir)
      File.symlink(target, File.join(dir, "cli-2.log"))
    end

    expect(check.call.notes).to eq([])
  end

  it "takes the facts from the script's file, not from the answer" do
    box.lines = good_lines.map { |l| l.sub("network=blocked", "network=open") }
    box.events = [ result(denied: refused, output: wanted.join("\n")) ]

    expect(check.call.failing).to eq([ "network=open" ])
  end

  it "ignores a script file that is a symlink" do
    box.events = good_events
    outside = File.join(tmp, "facts")
    File.write(outside, good_lines.join("\n"))
    box.fire = ->(path) { File.symlink(outside, File.join(File.dirname(path), "check.out")) }

    expect(check.call.failing).to include("token=missing")
  end

  it "fails with the reason, and removes its dirs, when the run raises" do
    box.error = Errno::ENOENT.new("podman")

    outcome = check.call

    expect(outcome.ok?).to be(false)
    expect(outcome.lines).to eq([ "check=error" ])
    expect(outcome.error).to eq("Errno::ENOENT: No such file or directory - podman")
    expect(File.exist?(paths.ctl_dir)).to be(false)
  end

  it "lets a missing login through" do
    home.no_login = true
    expect { check.call }.to raise_error(Triage::Processor::AgyHome::NoLogin)
    expect(File.exist?(paths.job_dir)).to be(false)
  end

  it "names throwaway dirs under the root" do
    made = described_class.at(root:, config:, agy_box: box, agy_home: home)
    made_paths = made.instance_variable_get(:@paths)
    expect(made_paths.job_dir).to start_with(File.join(File.expand_path(root), "jobs", "sandboxtest") + "/")
  end

  describe "the generated script, run by bash with stub curl and pgt" do
    # runs check.sh as the agent would, outside any sandbox, and writes no events
    let(:script_box_class) do
      Class.new do
        attr_reader :root

        def initialize(root, bin, env)
          @root = root
          @bin = bin
          @env = env
        end

        attr_accessor :before

        def run(**kw)
          @before&.call(kw)
          SandboxScriptStub.run(File.join(kw[:job_dir], "check.sh"), bin: @bin, env: @env)
          File.write(kw[:out], "")
          File.write(kw[:err], "")
          Triage::Processor::ContainerRun::Result.new(exit_code: 0, timed_out: false, aborted: false, duration_s: 1.0)
        end
      end
    end

    { nil => "network=open", "405" => "network=open", "000" => "network=blocked" }.each do |curl, line|
      it "says #{line} when #{curl ? "the stub proxy answers #{curl}" : "there is no curl"}" do
        pgt_root = File.join(tmp, "pgt")
        FileUtils.mkdir_p(File.join(pgt_root, "inst"))
        stub_box = script_box_class.new(root, SandboxScriptStub.bin(tmp, curl:), { "PGT_ROOT" => pgt_root })

        outcome = described_class.new(config:, agy_box: stub_box, agy_home: home, paths:).call

        expect(outcome.error).to be_nil
        expect(outcome.lines).to include(line, "token=hidden", "proc=hidden", "trees=visible", "pgt=ok", "write=ok")
      end
    end

    # without a sandbox the script's own process shows the real root under /proc/<pid>/root
    it "says proc=visible when the job home's token is there" do
      stub_box = script_box_class.new(root, SandboxScriptStub.bin(tmp, curl: "000"), {})
      stub_box.before = lambda do |kw|
        token = File.join(kw[:home], Triage::Processor::AgyHome::TOKEN)
        FileUtils.mkdir_p(File.dirname(token))
        File.write(token, "{}")
      end

      outcome = described_class.new(config:, agy_box: stub_box, agy_home: home, paths:).call

      expect(outcome.lines).to include("token=visible", "proc=visible")
    end
  end
end
