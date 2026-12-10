require "rails_helper"

RSpec.describe Bugs::Seed do
  before { Triage::Setup.call! }

  def triage_run(**attrs)
    create(:triage_run, verdict: "confirmed_bug", impact: "high", result: triage_result, **attrs)
  end

  def seed_with_human(first_impact)
    first = create(:triage_run, verdict: "confirmed_bug", impact: first_impact, result: triage_result("impact" => { "effect" => "crash", "level" => first_impact }))
    state = described_class.from_run!(first)
    reviewer = create(:user)
    state.update!(impact: "high")
    Bugs::Log.record!(topic_id: state.topic_id, kind: "edit", user: reviewer, diff: { "impact" => [ first_impact, "high" ] })
    [ first, state, reviewer ]
  end

  def rerun(first, level)
    create(:triage_run, topic: first.topic, verdict: "confirmed_bug", impact: level, result: triage_result("impact" => { "effect" => "crash", "level" => level }))
  end

  it "creates a state without a log row" do
    run = triage_run
    state = described_class.from_run!(run)
    expect(state).to have_attributes(verdict: "confirmed_bug", impact: "high", effect: "crash", affected_versions: [ "17" ], triage_run_id: run.id, human: false)
    expect(WikiEdit.count).to eq(0)
  end

  it "writes the LLM text on create and while nobody reviewed" do
    run = create(:triage_run, verdict: "confirmed_bug", impact: "low", result: triage_result("summary" => "LLM words"))
    state = described_class.from_run!(run)
    expect(state).to have_attributes(summary: "LLM words", impact_note: "easy to hit server restarts Reach: ordinary.")
    rerun = create(:triage_run, topic: run.topic, verdict: "confirmed_bug", impact: "low", result: triage_result("summary" => "New LLM words"))
    expect(described_class.from_run!(rerun).reload.summary).to eq("New LLM words")
    expect(WikiEdit.count).to eq(0)
  end

  it "rerun keeps edited text" do
    run = create(:triage_run, verdict: "confirmed_bug", impact: "low", result: triage_result("summary" => "LLM words"))
    state = Bugs::Seed.from_run!(run)
    Bugs::Review.new(topic: state.topic, user: create(:user)).edit!(lock_version: state.lock_version,
      attrs: state.slice(*Bugs::Seed::FIELDS).merge("summary" => "Human words"))
    rerun = create(:triage_run, topic: run.topic, verdict: "confirmed_bug", impact: "low", result: triage_result("summary" => "New LLM words"))
    expect(Bugs::Seed.from_run!(rerun).reload).to have_attributes(summary: "Human words", llm_differs: false)
  end

  it "follows the LLM while nobody reviewed" do
    first = create(:triage_run, verdict: "needs_info", impact: nil, result: triage_result("verdict" => "needs_info", "impact" => nil))
    described_class.from_run!(first)
    second = create(:triage_run, topic: first.topic, verdict: "confirmed_bug", impact: "high", result: triage_result)
    state = described_class.from_run!(second)
    expect(state).to have_attributes(verdict: "confirmed_bug", triage_run_id: second.id, llm_differs: false)
    expect(WikiEdit.where(kind: "llm_rerun").sole.diff["verdict"]).to eq(%w[needs_info confirmed_bug])
    expect(WikiEdit.where(kind: "llm_rerun").sole.diff["triage_run_id"]).to eq(second.id)
  end

  it "logs nothing when an unreviewed re-run repeats the values" do
    first = triage_run
    described_class.from_run!(first)
    second = triage_run(topic: first.topic)
    described_class.from_run!(second)
    expect(WikiEdit.count).to eq(0)
    expect(BugState.sole.triage_run_id).to eq(second.id)
  end

  it "keeps human values and flags a re-run that changes the LLM answer" do
    first, state, reviewer = seed_with_human("low")
    second = rerun(first, "medium")
    described_class.from_run!(second)
    expect(state.reload).to have_attributes(impact: "high", llm_differs: true, triage_run_id: second.id)
    row = WikiEdit.where(kind: "llm_rerun").sole
    expect(row.diff).to eq("impact" => %w[low medium], "triage_run_id" => second.id)
    expect(Activity.where(user: reviewer).count).to eq(1)
  end

  it "stays quiet when the re-run repeats the old LLM answer" do
    first, state, reviewer = seed_with_human("low")
    second = rerun(first, "low")
    described_class.from_run!(second)
    expect(state.reload).to have_attributes(llm_differs: false, triage_run_id: second.id)
    expect(WikiEdit.where(kind: "llm_rerun")).to be_empty
    expect(Activity.where(user: reviewer)).to be_empty
  end

  describe ".backfill!" do
    it "seeds topics with a done run and no state" do
      seeded_run = triage_run
      described_class.from_run!(seeded_run)
      triage_run
      create(:triage_run, status: "failed")
      expect(described_class.backfill!).to eq(1)
      expect(BugState.count).to eq(2)
      expect(described_class.backfill!).to eq(0)
    end
  end
end
