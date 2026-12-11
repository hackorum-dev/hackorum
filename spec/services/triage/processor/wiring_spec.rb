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

  described_class::RUNNERS.each do |name, (home_class, runner_class, quota_class, check_class)|
    context "with runner #{name}" do
      let(:overrides) { { runner: name } }

      it "builds every member on one resolved root and one container run, the runner's on one home" do
        real = File.join(tmp, "real")
        FileUtils.mkdir_p(real)
        File.symlink(real, File.join(tmp, "link"))
        set = build(File.join(tmp, "link"))

        expect(set.to_h.values).to all(be_truthy)
        root = File.realpath(real)
        expect(set.root).to eq(root)
        expect([ set.box.root, set.home.root, ivar(set.completer, :root) ]).to all(eq(root))
        expect([ set.home, set.runner, set.quota ].map(&:class)).to eq([ home_class, runner_class, quota_class ])
        expect([ set.runner, set.quota ].map { |o| ivar(o, :home) }).to all(be(set.home))
        expect(ivar(set.box, :container_run)).to be(set.container_run)
        expect([ set.runner, set.verifier ].map { |o| ivar(o, :box) }).to all(be(set.box))
        expect([ set.box, set.runner, set.quota, set.completer, set.verifier, set.uploads ].map { |o| ivar(o, :config) })
          .to all(be(config))
        expect(ivar(set.client, :prefix)).to eq("/api/triage")
        expect(set.sandbox_check).to be_a(Proc)
      end

      it "makes jobs from the shared members" do
        set = build(tmp)
        paths = Triage::Processor::Paths.new(root: set.root, topic_id: 7, run_id: 42)
        claim = Lineage::Processor::Client::Claim.new(run_id: 42, topic_id: 7, mode: "first", prompt_version: "p1")
        job = set.job_factory.call(paths:, claim:)
        %i[config runner completer verifier uploads quota home].each do |member|
          expect(ivar(job, member)).to be(set.public_send(member))
        end
        expect([ ivar(job, :stop), ivar(job, :say), ivar(job, :paths), ivar(job, :claim) ]).to eq([ stop, say, paths, claim ])
      end

      it "builds the check of the runner's sandbox" do
        set = build(tmp)
        check = described_class.sandbox_check_for(config:, root: set.root, box: set.box, home: set.home, say:)
        expect(check).to be_a(check_class)
        expect(%i[config box home say].map { |member| ivar(check, member) }).to eq([ config, set.box, set.home, say ])
        expect(ivar(check, :paths).root).to eq(set.root)
      end
    end
  end

  it "builds the codex members by default" do
    expect(build(tmp).runner).to be_a(Triage::CodexRunner)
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
      expect(ivar(runner.__getobj__, :box)).to be(first.box)
      runner.abort!
      expect(ivar(first.container_run, :aborted)).to be(true)

      expect(jobs.renew!).to be(jobs.set)
      fresh = jobs.set
      expect(fresh).not_to be(first)
      expect(jobs.runner).to be(runner)
      expect(jobs.quota).to be(quota)
      expect(runner.__getobj__).to be(fresh.runner)
      expect(quota.__getobj__).to be(fresh.quota)
      expect(ivar(ivar(runner.__getobj__, :box), :container_run)).to be(fresh.container_run)
      expect(ivar(fresh.container_run, :aborted)).to be(false)
      job = jobs.job_factory.call(paths: Triage::Processor::Paths.new(root: fresh.root, topic_id: 7, run_id: 42), claim:)
      expect(ivar(job, :runner)).to be(fresh.runner)
      expect(fresh.root).to eq(first.root)
    end
  end

  describe "the sandbox preflight" do
    it "is nil with sandbox_preflight off" do
      set = described_class.build(config: config.merge(sandbox_preflight: false), root: tmp, server: nil, token: nil, stop:, say:)
      expect(set.sandbox_check).to be_nil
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
