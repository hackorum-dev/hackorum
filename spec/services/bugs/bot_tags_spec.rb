require "rails_helper"

RSpec.describe Bugs::BotTags do
  before { Triage::Setup.call! }

  it "writes the state verdict and impact instead of the run's" do
    run = create(:triage_run, verdict: "confirmed_bug", repro_status: "reproduced", impact: "low", result: triage_result)
    Triage::Publisher.call(run)
    state = create(:bug_state, topic: run.topic, triage_run: run, verdict: "likely_not_a_bug", impact: nil, human: true)
    described_class.sync!(state)
    expect(Triage::BotNote.new(run.topic).note.body.lines.first.strip).to eq("@global #reproduced #likely-not-a-bug")
  end

  it "adds the impact tag when the state has one" do
    run = create(:triage_run, verdict: "needs_info", impact: nil, repro_status: "reproduced", result: triage_result("verdict" => "needs_info", "impact" => nil))
    state = create(:bug_state, topic: run.topic, triage_run: run, verdict: "confirmed_bug", impact: "medium", human: true)
    described_class.sync!(state)
    expect(Triage::BotNote.new(run.topic).note.body.lines.first.strip).to eq("@global #reproduced #confirmed-bug #impact-medium")
  end

  it "bot note uses edited summary" do
    run = create(:triage_run, verdict: "confirmed_bug", repro_status: "reproduced", impact: "low", result: triage_result("summary" => "LLM words"))
    Triage::Publisher.call(run)
    state = Bugs::Seed.from_run!(run)
    Bugs::Review.new(topic: run.topic, user: create(:user))
                .edit!(lock_version: state.lock_version, attrs: state.slice(*Bugs::Seed::FIELDS).merge("summary" => "Human words"))
    expect(Triage::BotNote.new(run.topic).note.body).to end_with("Human words")
  end

  it "appends multi_report findings to the edited summary" do
    run = create(:triage_run, verdict: "multi_report", impact: nil, repro_status: "reproduced",
                 result: triage_result("verdict" => "multi_report", "findings" => %w[one two]))
    state = create(:bug_state, topic: run.topic, triage_run: run, verdict: "multi_report", impact: nil, effect: nil, human: true, summary: "Human words")
    described_class.sync!(state)
    expect(Triage::BotNote.new(run.topic).note.body.lines.drop(1).join).to eq("Human words\n- one\n- two")
  end

  it "falls back to the run summary when the state has none" do
    run = create(:triage_run, verdict: "confirmed_bug", repro_status: "reproduced", impact: "low", result: triage_result("summary" => "LLM words"))
    state = create(:bug_state, topic: run.topic, triage_run: run, human: true, summary: "")
    described_class.sync!(state)
    expect(Triage::BotNote.new(run.topic).note.body).to end_with("LLM words")
  end

  describe ".publish!" do
    it "uses the human state, else the run" do
      run = create(:triage_run, verdict: "confirmed_bug", repro_status: "reproduced", impact: "low", result: triage_result("summary" => "LLM words"))
      described_class.publish!(run)
      expect(Triage::BotNote.new(run.topic).note.body).to end_with("LLM words")
      create(:bug_state, topic: run.topic, triage_run: run, human: true, summary: "Human words")
      described_class.publish!(run)
      expect(Triage::BotNote.new(run.topic).note.body).to end_with("Human words")
    end
  end

  it "does nothing without a run" do
    state = create(:bug_state, triage_run: nil)
    expect { described_class.sync!(state) }.not_to raise_error
  end
end
