require "rails_helper"

RSpec.describe Classify::LocalRun do
  let(:result_json) do
    { kind: "feature", size: "minor", enhancement: false, not_a_bug: false, join_linked: [], group: { id: nil, new_name: nil, new_summary: nil, new_parent_id: nil },
      feature_name: "x", evidence: [ "e" ], confidence: "high" }.to_json
  end
  let(:topic) do
    t = create(:topic)
    create(:message, topic: t)
    t.reload
  end

  around { |ex| Dir.mktmpdir { |dir| @dir = dir; ex.run } }

  let(:answer) { result_json }
  let(:runner) do
    instance_double(Lineage::CodexRunner, model: "m", effort: "low").tap do |r|
      allow(r).to receive(:call) do |paths|
        expect(File.exist?(File.join(paths.job_dir, "prompt.md"))).to be(true)
        File.write(paths.result, answer)
        Lineage::CodexRunner::Result.new(exit_code: 0, usage: { input_tokens: 100, cached_input_tokens: 40, output_tokens: 10 })
      end
    end
  end

  before do
    Classify::Setup.call!
    create(:release_tag, name: Classify::Scope.window_tag, released_at: Time.zone.parse("2024-05-21"))
  end

  def run_local(**opts)
    described_class.call(topic:, runner:, paths: ->(topic_id, run_id) { Triage::Processor::Paths.new(root: @dir, topic_id:, run_id:) }, **opts)
  end

  it "returns result and usage and writes nothing" do
    out = run_local
    expect(out[:result]).to include("kind" => "feature", "size" => "minor")
    expect(out[:usage]).to eq(input_tokens: 100, cached_input_tokens: 40, output_tokens: 10)
    expect(out[:duration_s]).to be_a(Float)
    expect(out[:failure_kind]).to be_nil
    expect(ClassificationRun.count).to eq(0)
    expect(Classify::BotNote.new(topic).note).to be_nil
  end

  it "ingests into a local run" do
    out = run_local(ingest: true)
    expect(out[:failure_kind]).to be_nil
    expect(Classify::BotNote.new(topic).note.body).to eq("@global #feature #minor")
    expect(ClassificationRun.sole).to have_attributes(
      status: "done", worker: "local", phase: "new", model: "m", effort: "low",
      message_count: 1, through_message_id: topic.last_message_id, input_tokens: 100, output_tokens: 10
    )
  end

  context "with a result that does not fit the schema" do
    let(:answer) { "{}" }

    it "records a schema failure" do
      out = run_local(ingest: true)
      expect(out[:failure_kind]).to eq("schema")
      expect(ClassificationRun.sole).to have_attributes(status: "failed", failure_kind: "schema")
    end
  end
end
