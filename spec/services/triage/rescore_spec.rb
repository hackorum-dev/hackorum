require "rails_helper"

RSpec.describe Triage::Rescore do
  before { Triage::Setup.call! }

  let(:old_impact) { { "effect" => "crash", "reach" => "specific", "level" => "medium", "production_effect" => "segfault", "rationale" => "old" } }
  let(:run) { create(:triage_run, verdict: "confirmed_bug", impact: "medium", hardening: true, result: triage_result("impact" => old_impact, "hardening" => { "is" => true, "reason" => "any role" })) }

  def entry(**over)
    { "topic_id" => run.topic_id, "before" => { "effect" => "crash", "reach" => "specific", "level" => "medium", "hardening" => true },
      "effect" => "crash", "reach" => "ordinary", "level" => "high", "hardening" => { "is" => true, "reason" => "any role, plain SQL" },
      "rationale" => "new" }.merge(over.transform_keys(&:to_s))
  end

  it "rewrites the impact of the current run and keeps the old one" do
    Bugs::Seed.from_run!(run)
    expect(described_class.apply_one!(entry, label: "r1")).to eq(:applied)
    run.reload
    expect(run.impact).to eq("high")
    expect(run.result["impact"]).to eq(old_impact.merge("reach" => "ordinary", "level" => "high", "rationale" => "new"))
    expect(run.result["hardening"]).to eq("is" => true, "reason" => "any role, plain SQL")
    expect(run.result["impact_history"]).to eq([ { "label" => "r1", "impact" => old_impact, "hardening" => { "is" => true, "reason" => "any role" } } ])
    expect(BugState.find_by(topic_id: run.topic_id)).to have_attributes(impact: "high", impact_note: "new segfault Reach: ordinary.")
  end

  it "is idempotent" do
    described_class.apply_one!(entry, label: "r1")
    expect(described_class.apply_one!(entry, label: "r1")).to eq(:stale)
    expect(run.reload.result["impact_history"].size).to eq(1)
  end

  it "counts a held topic and continues with the next entry" do
    create(:triage_hold, topic: run.topic, triage_run: run)
    other_run = create(:triage_run, verdict: run.verdict, impact: run.impact, hardening: run.hardening, result: run.result)
    old_result = run.result

    expect(described_class.apply!([ entry, entry(topic_id: other_run.topic_id) ], label: "r1")).to eq(held: 1, applied: 1)
    expect(run.reload.result).to eq(old_result)
    expect(BugState.find_by(topic_id: run.topic_id)).to be_nil
    expect(other_run.reload.impact).to eq("high")
  end

  it "applies a rating after the hold is released" do
    run.update!(held: "security")
    create(:triage_hold, topic: run.topic, triage_run: run)
    Triage::Holds.release!(run.topic, by: create(:user))

    expect(described_class.apply_one!(entry, label: "r1")).to eq(:applied)
    expect(run.reload.impact).to eq("high")
  end

  it "skips a run rated differently since scoring" do
    other = entry("before" => entry["before"].merge("level" => "low"))
    expect(described_class.apply_one!(other, label: "r1")).to eq(:stale)
    expect(run.reload.impact).to eq("medium")
  end

  it "leaves an unchanged rating alone" do
    same = entry("reach" => "specific", "level" => "medium", "hardening" => { "is" => true, "reason" => "x" })
    expect(described_class.apply_one!(same, label: "r1")).to eq(:unchanged)
    expect(run.reload.result["impact"]["rationale"]).to eq("old")
  end

  it "keeps a human-reviewed state and flags the difference" do
    state = Bugs::Seed.from_run!(run)
    state.update!(human: true)
    described_class.apply_one!(entry, label: "r1")
    expect(state.reload).to have_attributes(impact: "medium", llm_differs: true)
  end

  it "rejects a bad entry" do
    expect { described_class.apply_one!(entry("level" => "urgent"), label: "r1") }.to raise_error(ArgumentError)
  end
end
