require "rails_helper"
require "tmpdir"

RSpec.describe Triage::Processor::Wiring do
  let(:tmp) { Dir.mktmpdir("wiring") }
  let(:overrides) { {} }
  let(:config) { Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, overrides) }
  let(:stop) { Lineage::Processor::StopFlag.new }
  let(:say) { ->(_) { } }

  after { FileUtils.rm_rf(tmp) }

  def build(root, server: "http://127.0.0.1:9", token: "t")
    described_class.build(config:, root:, server:, token:, stop:, say:)
  end

  def ivar(object, name) = object.instance_variable_get(:"@#{name}")

  %w[codex agy].each do |name|
    context "with runner #{name}" do
      let(:overrides) { { runner: name } }

      it "builds every member on one resolved root and one container run" do
        real = File.join(tmp, "real")
        FileUtils.mkdir_p(real)
        File.symlink(real, File.join(tmp, "link"))
        set = build(File.join(tmp, "link"))

        expect(set.to_h.values).to all(be_truthy)
        root = File.realpath(real)
        expect(set.root).to eq(root)
        expect([ set.box.root, set.home.root, ivar(set.quota, :root), ivar(set.completer, :root) ]).to all(eq(root))
        expect(ivar(set.box, :container_run)).to be(set.container_run)
        expect([ set.runner, set.verifier ].map { |o| ivar(o, :agy_box) }).to all(be(set.box))
        expect([ set.box, set.runner, set.quota, set.completer, set.verifier, set.uploads ].map { |o| ivar(o, :config) })
          .to all(be(config))
        expect(set.client).to be_a(Triage::Processor::Client)
        expect(ivar(set.client, :prefix)).to eq("/api/triage")
      end

      it "makes jobs from the shared members, with the runner's home" do
        set = build(tmp)
        paths = Triage::Processor::Paths.new(root: set.root, topic_id: 7, run_id: 42)
        claim = Lineage::Processor::Client::Claim.new(run_id: 42, topic_id: 7, mode: "first", prompt_version: "p1")
        job = set.job_factory.call(paths:, claim:)
        expect(job).to be_a(Triage::Processor::Job)
        %i[config runner completer verifier uploads quota].each do |member|
          expect(ivar(job, member)).to be(set.public_send(member))
        end
        expect(ivar(job, :home)).to be(set.home)
        expect(ivar(job, :stop)).to be(stop)
        expect(ivar(job, :say)).to be(say)
        expect(ivar(job, :paths)).to be(paths)
        expect(ivar(job, :claim)).to be(claim)
      end

      it "builds the check of the runner's sandbox" do
        set = build(tmp)
        check = described_class.sandbox_check_for(config:, root: set.root, box: set.box, home: set.home, say:)
        expect(check).to be_a(name == "codex" ? Triage::Processor::CodexSandboxCheck : Triage::Processor::SandboxCheck)
        expect([ ivar(check, :config), ivar(check, :agy_box), ivar(check, :say) ]).to eq([ config, set.box, say ])
        expect(ivar(check, name == "codex" ? :codex_home : :agy_home)).to be(set.home)
        expect(ivar(check, :paths).root).to eq(set.root)
      end
    end
  end

  it "builds the codex members by default" do
    set = build(tmp)
    expect(config.runner).to eq("codex")
    expect(set.home).to be_a(Triage::Processor::CodexHome)
    expect(set.runner).to be_a(Triage::CodexRunner)
    expect(set.quota).to be_a(Triage::Processor::CodexQuota)
    expect([ set.runner, set.quota ].map { |o| ivar(o, :codex_home) }).to all(be(set.home))
  end

  it "checks uploads against the codex login through the job's home" do
    set = build(tmp)
    token = "eyJ#{'a' * 40}"
    File.write(File.join(set.home.path, "auth.json"), JSON.generate(tokens: { access_token: token }))
    paths = Triage::Processor::Paths.new(root: set.root, topic_id: 7, run_id: 42)
    claim = Lineage::Processor::Client::Claim.new(run_id: 42, topic_id: 7, mode: "first", prompt_version: "p1")
    home = ivar(set.job_factory.call(paths:, claim:), :home)
    expect(home.secrets(paths.home)).to eq([ token ])
  end

  context "with runner agy" do
    let(:overrides) { { runner: "agy" } }

    it "builds the agy members" do
      set = build(tmp)
      expect(set.home).to be_a(Triage::Processor::AgyHome)
      expect(set.runner).to be_a(Triage::AgyRunner)
      expect(set.quota).to be_a(Triage::Processor::Quota)
      expect([ set.runner, set.quota ].map { |o| ivar(o, :agy_home) }).to all(be(set.home))
      expect(ivar(set.quota, :agy_box)).to be(set.box)
    end
  end

  context "with runner claude" do
    let(:overrides) { { runner: "claude" } }

    it "builds the claude members on the shared box" do
      set = build(tmp)
      expect(set.home).to be_a(Triage::Processor::ClaudeHome)
      expect(set.home.root).to eq(set.root)
      expect(set.runner).to be_a(Triage::ClaudeRunner)
      expect(set.quota).to be_a(Triage::Processor::ClaudeQuota)
      expect([ set.runner, set.quota ].map { |o| ivar(o, :claude_home) }).to all(be(set.home))
      expect([ set.runner, set.quota ].map { |o| ivar(o, :config) }).to all(be(config))
      expect(ivar(set.runner, :agy_box)).to be(set.box)
      expect(set.sandbox_check).to be_a(Proc)
    end

    it "builds the check of claude's sandbox" do
      set = build(tmp)
      check = described_class.sandbox_check_for(config:, root: set.root, box: set.box, home: set.home, say:)
      expect(check).to be_a(Triage::Processor::ClaudeSandboxCheck)
      expect([ ivar(check, :config), ivar(check, :agy_box), ivar(check, :say) ]).to eq([ config, set.box, say ])
      expect(ivar(check, :claude_home)).to be(set.home)
      expect(ivar(check, :paths).root).to eq(set.root)
    end

    it "runs the claude check as the preflight" do
      set = build(tmp)
      result = Object.new
      check = instance_double(Triage::Processor::ClaudeSandboxCheck, call: result)
      expect(Triage::Processor::ClaudeSandboxCheck).to receive(:at)
        .with(root: set.root, config:, agy_box: set.box, claude_home: set.home, say:).and_return(check)
      expect(Triage::Processor::SandboxCheck).not_to receive(:at)
      expect(set.sandbox_check.call).to be(result)
    end
  end

  it "expands a root that does not exist yet" do
    set = build(File.join(tmp, "new", "..", "new"))
    expect(set.root).to eq(File.join(tmp, "new"))
    expect(set.box.root).to eq(set.root)
  end

  it "builds no client without a server or token" do
    expect(build(tmp, server: nil, token: nil).client).to be_nil
    expect(build(tmp, token: nil).client).to be_nil
  end

  describe ".per_job" do
    let(:claim) { Lineage::Processor::Client::Claim.new(run_id: 42, topic_id: 7, mode: "first", prompt_version: "p1") }

    it "puts a fresh set behind the same runner, quota and job factory" do
      jobs = described_class.per_job(config:, root: tmp, server: nil, token: nil, stop:, say:)
      first = jobs.set
      runner = jobs.runner
      quota = jobs.quota
      expect(ivar(runner.__getobj__, :agy_box)).to be(first.box)
      runner.abort!
      expect(ivar(first.container_run, :aborted)).to be(true)

      expect(jobs.renew!).to be(jobs.set)
      fresh = jobs.set
      expect(fresh).not_to be(first)
      expect(jobs.runner).to be(runner)
      expect(jobs.quota).to be(quota)
      expect(runner.__getobj__).to be(fresh.runner)
      expect(quota.__getobj__).to be(fresh.quota)
      expect(ivar(ivar(runner.__getobj__, :agy_box), :container_run)).to be(fresh.container_run)
      expect(ivar(fresh.container_run, :aborted)).to be(false)
      job = jobs.job_factory.call(paths: Triage::Processor::Paths.new(root: fresh.root, topic_id: 7, run_id: 42), claim:)
      expect(ivar(job, :runner)).to be(fresh.runner)
      expect(fresh.root).to eq(first.root)
    end
  end

  describe "the sandbox preflight" do
    let(:result) { Object.new }

    it "runs the codex check by default, with the set's home and box" do
      set = build(tmp)
      check = instance_double(Triage::Processor::CodexSandboxCheck, call: result)
      expect(Triage::Processor::CodexSandboxCheck).to receive(:at)
        .with(root: set.root, config:, agy_box: set.box, codex_home: set.home, say:).and_return(check)
      expect(Triage::Processor::SandboxCheck).not_to receive(:at)
      expect(set.sandbox_check.call).to be(result)
    end

    it "runs the agy check with runner agy" do
      overrides[:runner] = "agy"
      set = build(tmp)
      check = instance_double(Triage::Processor::SandboxCheck, call: result)
      expect(Triage::Processor::SandboxCheck).to receive(:at)
        .with(root: set.root, config:, agy_box: set.box, agy_home: set.home, say:).and_return(check)
      expect(Triage::Processor::CodexSandboxCheck).not_to receive(:at)
      expect(set.sandbox_check.call).to be(result)
    end

    it "is nil with sandbox_preflight off or agy's skip_permissions on" do
      [ { sandbox_preflight: false }, { runner: "agy", sandbox_preflight: false }, { runner: "agy", skip_permissions: true } ]
        .each do |changes|
          set = described_class.build(config: config.merge(**changes), root: tmp, server: nil, token: nil, stop:, say:)
          expect(set.sandbox_check).to be_nil, changes.inspect
        end
    end
  end

  describe ".not_built" do
    it "is nil with the mirror and builds.json, else the message" do
      expect(described_class.not_built(tmp)).to eq("the triage box is not built: run task triage-refresh")
      FileUtils.mkdir_p(File.join(tmp, "repo.git"))
      expect(described_class.not_built(tmp)).to be_a(String)
      FileUtils.mkdir_p(File.join(tmp, "inst", "builds.json"))
      expect(described_class.not_built(tmp)).to be_a(String)
      FileUtils.rm_rf(File.join(tmp, "inst", "builds.json"))
      File.write(File.join(tmp, "inst", "builds.json"), "{}")
      expect(described_class.not_built(tmp)).to be_nil
    end
  end
end
