require "rails_helper"
require "tmpdir"

RSpec.describe Triage::Processor::Wiring do
  let(:tmp) { Dir.mktmpdir("wiring") }
  let(:config) { Triage::Processor::Config.load }
  let(:stop) { Lineage::Processor::StopFlag.new }
  let(:say) { ->(_) { } }

  after { FileUtils.rm_rf(tmp) }

  def build(root, server: "http://127.0.0.1:9", token: "t")
    described_class.build(config:, root:, server:, token:, stop:, say:)
  end

  def ivar(object, name) = object.instance_variable_get(:"@#{name}")

  it "builds every member on one resolved root and one container run" do
    real = File.join(tmp, "real")
    FileUtils.mkdir_p(real)
    File.symlink(real, File.join(tmp, "link"))
    set = build(File.join(tmp, "link"))

    expect(set.to_h.values).to all(be_truthy)
    root = File.realpath(real)
    expect(set.root).to eq(root)
    expect([ set.agy_box.root, set.agy_home.root, ivar(set.quota, :root), ivar(set.completer, :root) ]).to all(eq(root))
    expect(ivar(set.agy_box, :container_run)).to be(set.container_run)
    expect([ set.runner, set.quota, set.verifier ].map { |o| ivar(o, :agy_box) }).to all(be(set.agy_box))
    expect([ set.runner, set.quota ].map { |o| ivar(o, :agy_home) }).to all(be(set.agy_home))
    expect([ set.agy_box, set.runner, set.quota, set.completer, set.verifier, set.uploads ].map { |o| ivar(o, :config) })
      .to all(be(config))
    expect(set.client).to be_a(Triage::Processor::Client)
    expect(ivar(set.client, :prefix)).to eq("/api/triage")
  end

  it "expands a root that does not exist yet" do
    set = build(File.join(tmp, "new", "..", "new"))
    expect(set.root).to eq(File.join(tmp, "new"))
    expect(set.agy_box.root).to eq(set.root)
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
      expect(ivar(runner.__getobj__, :agy_box)).to be(first.agy_box)
      runner.abort!
      expect(ivar(first.container_run, :aborted)).to be(true)

      expect(jobs.renew!).to be(jobs.set)
      fresh = jobs.set
      expect(fresh).not_to be(first)
      expect(jobs.runner).to be(runner)
      expect(jobs.quota).to be(quota)
      expect(ivar(ivar(runner.__getobj__, :agy_box), :container_run)).to be(fresh.container_run)
      expect(ivar(ivar(quota.__getobj__, :agy_box), :container_run)).to be(fresh.container_run)
      expect(ivar(fresh.container_run, :aborted)).to be(false)
      job = jobs.job_factory.call(paths: Triage::Processor::Paths.new(root: fresh.root, topic_id: 7, run_id: 42), claim:)
      expect(ivar(job, :runner)).to be(fresh.runner)
      expect(fresh.root).to eq(first.root)
    end
  end

  describe "the sandbox check" do
    def config_with(**changes) = Triage::Processor::Config.load.merge(changes)

    it "is there by default, as a callable" do
      expect(build(tmp).sandbox_check).to respond_to(:call)
    end

    it "is nil with sandbox_preflight off or skip_permissions on" do
      [ { sandbox_preflight: false }, { skip_permissions: true } ].each do |changes|
        set = described_class.build(config: config_with(**changes), root: tmp, server: nil, token: nil, stop:, say:)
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

  it "makes jobs from the shared members" do
    set = build(tmp)
    paths = Triage::Processor::Paths.new(root: set.root, topic_id: 7, run_id: 42)
    claim = Lineage::Processor::Client::Claim.new(run_id: 42, topic_id: 7, mode: "first", prompt_version: "p1")
    job = set.job_factory.call(paths:, claim:)
    expect(job).to be_a(Triage::Processor::Job)
    %i[config runner completer verifier uploads agy_home quota].each do |member|
      expect(ivar(job, member)).to be(set.public_send(member))
    end
    expect(ivar(job, :stop)).to be(stop)
    expect(ivar(job, :say)).to be(say)
    expect(ivar(job, :paths)).to be(paths)
    expect(ivar(job, :claim)).to be(claim)
  end
end
