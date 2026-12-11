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

  let(:box) { box_with }

  before do
    FileUtils.mkdir_p(root)
    File.write(File.join(codex_home.path, "auth.json"), JSON.generate(tokens: { access_token: "a" * 30 }))
  end

  after { FileUtils.rm_rf(tmp) }

  def check(on = paths) = described_class.new(config:, box:, home: codex_home, paths: on, say: ->(l) { said << l })

  # writes what check.sh and codex would: the script's file, its output and codex's stderr; keeps what it found
  def box_with(lines: good_lines, stdout: nil, stderr: "", fire: nil, error: nil)
    TriageFakes::Box.new(lambda do |kw|
      @seen = Dir.glob("**/*", File::FNM_DOTMATCH, base: kw[:job_dir]).to_h do |rel|
        path = File.join(kw[:job_dir], rel)
        [ rel, File.file?(path) ? File.read(path) : :dir ]
      end
      @home_config = File.read(File.join(kw[:home], "config.toml"))
      raise error if error

      File.write(File.join(kw[:job_dir], "check.out"), lines.map { |l| "#{l}\n" }.join) if lines
      fire&.call(kw[:job_dir])
      { out: stdout || lines.to_a.map { |l| "#{l}\n" }.join, err: stderr }
    end)
  end

  def facts_with(change) = good_lines.map { |l| l.start_with?("#{change.split("=").first}=") ? change : l }

  it "holds when the script saw everything it should" do
    box = box_with(stderr: "codex stderr\n")

    outcome = described_class.new(config:, box:, home: codex_home, paths:).call

    expect(outcome).to have_attributes(ok?: true, lines: good_lines, denied: 0, stderr: "codex stderr\n", error: nil,
                                       notes: [], answer: good_lines.map { |l| "#{l}\n" }.join)
  end

  it "runs codex sandbox with the runner's options and config in an agent container, and removes its dirs" do
    check.call

    call = box.calls.sole
    expect(call).to include(name: "triage-sandboxtest-1", timeout: 120, home: codex_home.path, home_env: "CODEX_HOME",
                            job_dir: paths.job_dir, proxy_dir: paths.proxy_dir, err: paths.stderr(1))
    options = Triage::CodexRunner.sandbox_options(codex_home.path, paths.proxy_dir)
    expect(call[:cmd]).to eq([ "codex", "sandbox", *options, "--", "bash", "#{paths.job_dir}/check.sh" ])
    expect(@home_config).to eq(File.read(Triage::Processor::CodexHome::CONFIG_PATH))
    expect([ paths.job_dir, paths.ctl_dir ].map { |d| File.exist?(d) }).to eq([ false, false ])
  end

  it "plants a project config that would open the home and hide a file of the job dir" do
    check.call

    expect(@seen.fetch(".codex/config.toml")).to eq(<<~TOML)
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
    expect(@seen.fetch("project.mark")).to eq("")
  end

  described_class::WANTED.each do |key, want|
    it "fails on #{key} other than #{want}" do
      box = box_with(lines: facts_with("#{key}=bad"))

      expect(described_class.new(config:, box:, home: codex_home, paths:).call.failing).to eq([ "#{key}=bad" ])
    end
  end

  describe "what every runner's check does" do
    it "takes the facts from the script's file, not from its output, and ignores a link at the file" do
      box = box_with(lines: facts_with("network=open"), stdout: good_lines.join("\n"))
      expect(described_class.new(config:, box:, home: codex_home, paths:).call.failing).to eq([ "network=open" ])

      outside = File.join(tmp, "facts")
      File.write(outside, good_lines.join("\n"))
      box = box_with(lines: nil, fire: ->(job_dir) { File.symlink(outside, File.join(job_dir, "check.out")) })
      outcome = described_class.new(config:, box:, home: codex_home, paths:).call
      expect(outcome.failing).to eq(good_lines.map { |l| "#{l.split("=").first}=missing" })
    end

    it "keeps the CLI's lines about its sandbox from stderr, nothing else of it" do
      stderr = "starting\nbwrap: No permissions to create a new namespace\nsandbox token abc\nSandbox denied\x1b[31m\nother\n"
      box = box_with(stderr:)

      expect(described_class.new(config:, box:, home: codex_home, paths:).call.notes)
        .to eq([ "bwrap: No permissions to create a new namespace", "Sandbox denied?[31m" ])
    end

    it "fails with the reason, and removes its dirs, when the run raises" do
      box = box_with(error: Errno::ENOENT.new("podman"))

      outcome = described_class.new(config:, box:, home: codex_home, paths:).call

      expect(outcome).to have_attributes(ok?: false, lines: [ "check=error" ],
                                         error: "Errno::ENOENT: No such file or directory - podman")
      expect(outcome.failing).to include("token=missing", "project=missing")
      expect([ paths.job_dir, paths.ctl_dir ].map { |d| File.exist?(d) }).to eq([ false, false ])
    end

    it "lets a missing login through, before it makes any dir" do
      File.unlink(File.join(codex_home.path, "auth.json"))

      expect { check.call }.to raise_error(Triage::Processor::CodexHome::NoLogin)
      expect(box.calls).to be_empty
      expect(File.exist?(paths.ctl_dir)).to be(false)
    end
  end

  describe "the generated script, run by bash with stub curl and pgt" do
    # runs the command's script outside any sandbox
    def script_box(bin, env, before: nil)
      TriageFakes::Box.new(*Array.new(2) do
        lambda do |kw|
          before&.call
          out, err, = SandboxScriptStub.run(kw[:cmd].last, bin:, env:)
          { out:, err: }
        end
      end)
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
        box = script_box(SandboxScriptStub.bin(tmp, curl:, egress:), { "PGT_ROOT" => pgt_root })

        outcome = described_class.new(config:, box:, home: codex_home, paths:).call

        expect(outcome.lines).to include(*lines, "trees=visible", "pgt=ok", "listen=ok", "unix=ok", "write=ok",
                                         "project=ignored")
        expect(outcome.lines.size).to eq(11)
      end
    end

    # without a sandbox the script's own process shows the real root under /proc/<pid>/root
    it "says proc=visible when the login is there under a process's root, proc=hidden when it is not" do
      bin = SandboxScriptStub.bin(tmp, curl: "000")

      expect(described_class.new(config:, box: script_box(bin, {}), home: codex_home, paths:).call.lines)
        .to include("proc=visible")

      auth = File.join(codex_home.path, "auth.json")
      box = script_box(bin, {}, before: -> { File.rename(auth, "#{auth}.away") })
      outcome = described_class.new(config:, box:, home: codex_home, paths:).call

      expect(outcome.lines).to include("proc=hidden", "token=hidden")
    end
  end
end
