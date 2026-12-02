require "rails_helper"
require "tmpdir"

RSpec.describe Triage::Processor::JobState do
  let(:tmp) { Dir.mktmpdir("state") }
  let(:paths) { Triage::Processor::Paths.new(root: tmp, topic_id: 7, run_id: 42).create! }
  let(:claim) { Lineage::Processor::Client::Claim.new(run_id: 42, topic_id: 7, mode: "fresh", prompt_version: "p1") }

  after { FileUtils.rm_rf(tmp) }

  it "saves and reads back, with defaults for the fields an older state lacks" do
    state = described_class.fresh(paths, claim)
    state["turn"] = 3
    state.save
    expect(described_class.read(paths).to_h).to include("topic_id" => 7, "run_id" => 42, "server_run_id" => 42,
                                                        "prompt_version" => "p1", "stage" => "agent", "turn" => 3, "parks" => 0)
    File.write(paths.state, JSON.generate("stage" => "verify", "turn" => 2, "other" => 1))
    read = described_class.read(paths)
    expect(read.to_h).to include("stage" => "verify", "turn" => 2, "verify_seconds" => 0.0)
    expect(read.to_h).not_to have_key("other")
    expect(read.resumable?).to be(true)
  end

  it "flushes the new state to disk before it replaces the old one" do
    order = []
    allow_any_instance_of(File).to receive(:fsync) { order << :fsync }
    allow(File).to receive(:rename).and_wrap_original do |original, *args|
      order << :rename
      original.call(*args)
    end
    described_class.fresh(paths, claim).save
    expect(order).to eq(%i[fsync rename])
    expect(File.exist?("#{paths.state}.tmp")).to be(false)
  end

  it "names the runner it was saved with, agy for a state saved without one" do
    state = described_class.fresh(paths, claim)
    expect(state.runner).to eq("agy")
    state["runner"] = "codex"
    state.save
    expect(described_class.read(paths).runner).to eq("codex")
    File.write(paths.state, JSON.generate("stage" => "agent", "conversation_id" => "c1"))
    expect(described_class.read(paths).runner).to eq("agy")
    expect(described_class.read(paths).to_h).to include("runner" => nil)
  end

  it "refuses an unknown field" do
    expect { described_class.fresh(paths, claim)["turns"] = 1 }.to raise_error(ArgumentError)
  end

  it "reads nil for a missing state, a broken one and one that is not an object" do
    expect(described_class.read(paths)).to be_nil
    File.write(paths.state, "{")
    expect(described_class.read(paths)).to be_nil
    File.write(paths.state, "[]")
    expect(described_class.read(paths)).to be_nil
  end

  it "is not resumable when done" do
    File.write(paths.state, JSON.generate("stage" => "done"))
    expect(described_class.read(paths).resumable?).to be(false)
  end

  it "is resumable in the stages agent, verify and upload" do
    %w[agent verify upload].each do |stage|
      File.write(paths.state, JSON.generate("stage" => stage))
      expect(described_class.read(paths).resumable?).to be(true), stage
    end
  end
end
