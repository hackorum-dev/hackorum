require "rails_helper"

RSpec.describe Triage::Holds do
  before { Triage::Setup.call! }
  let(:topic) { create(:topic) }
  let(:admin) { create(:user, admin: true) }

  def run_with(security:, **attrs)
    create(:triage_run, topic:, status: "claimed",
                        result: triage_result("security" => { "is_security" => security, "attacker" => "a", "lacks" => "l", "gains" => "g", "reason" => "r" }), **attrs)
  end

  def finish(run, held, **attrs)
    run.update!(status: "done", held:, verdict: "needs_info", repro_status: "unclear", **attrs)
  end

  it "publishes a non-security run without any setting" do
    expect(described_class.decide!(run_with(security: false))).to be_nil
  end

  it "holds a security result as security" do
    expect(described_class.decide!(run_with(security: true))).to eq("security")
  end

  it "holds a security result and every later run of the thread" do
    first = run_with(security: true)
    expect(described_class.decide!(first)).to eq("security")
    expect(described_class.active(topic.id)).to have_attributes(reason: "security", triage_run_id: first.id)
    expect(described_class.decide!(run_with(security: false))).to eq("security")
    expect(TriageHold.count).to eq(1)
  end

  it "holds a mechanical case as security when the result says it is not" do
    run = run_with(security: false)
    expect(described_class.decide!(run, mechanical: true)).to eq("security")
    expect(described_class.active(topic.id)).to have_attributes(triage_run_id: run.id)
  end

  it "takes the result as an argument" do
    run = create(:triage_run, topic:, status: "claimed")
    data = triage_result("security" => { "is_security" => true, "attacker" => "a", "lacks" => "l", "gains" => "g", "reason" => "r" })
    expect(described_class.decide!(run, result: data)).to eq("security")
  end

  it "ends with clear, and a cleared thread is not held again by the agent" do
    first = run_with(security: true)
    first.update!(status: "done", held: described_class.decide!(first), verdict: "confirmed_bug", repro_status: "reproduced", impact: "high")
    described_class.clear!(topic, by: admin)
    expect(first.reload).to have_attributes(released_by_id: admin.id)
    expect(first.released_at).to be_present
    expect(Triage::BotNote.new(topic).note).to be_present
    expect(described_class.cleared?(topic.id)).to be(true)
    expect(described_class.active(topic.id)).to be_nil
    expect(described_class.decide!(run_with(security: true))).to be_nil
    expect(described_class.decide!(run_with(security: true), mechanical: true)).to eq("security")
  end

  it "releases one hold, a later security result starts a new one" do
    first = run_with(security: true)
    first.update!(status: "done", held: described_class.decide!(first), verdict: "needs_info", repro_status: "unclear")
    described_class.release!(topic, by: admin)
    expect(described_class.active(topic.id)).to be_nil
    expect(TriageHold.sole).to have_attributes(decision: "released", decided_by_id: admin.id)
    expect(described_class.decide!(run_with(security: true))).to eq("security")
    expect(TriageHold.count).to eq(2)
  end

  it "release publishes the current run only and leaves earlier held runs held" do
    first = run_with(security: true, created_at: 2.days.ago)
    finish(first, described_class.decide!(first))
    second = run_with(security: false)
    finish(second, described_class.decide!(second))
    described_class.release!(topic, by: admin)
    expect(first.reload.released_at).to be_nil
    expect(second.reload.released_at).to be_present
    expect(Triage::BotNote.new(topic).note).to be_present
  end

  it "release keeps the human note of a reviewed bug" do
    first = run_with(security: true)
    finish(first, described_class.decide!(first))
    create(:bug_state, topic:, triage_run: first, human: true, verdict: "likely_not_a_bug", impact: nil, effect: nil, summary: "Human words")
    described_class.release!(topic, by: admin)
    body = Triage::BotNote.new(topic).note.body
    expect(body.lines.first).to include("#likely-not-a-bug")
    expect(body).to end_with("Human words")
  end

  it "clear releases every security-held run of the thread" do
    first = run_with(security: true, created_at: 2.days.ago)
    finish(first, described_class.decide!(first))
    second = run_with(security: false)
    finish(second, described_class.decide!(second))
    described_class.clear!(topic, by: admin)
    expect([ first, second ].map { |r| r.reload.released_by_id }).to eq([ admin.id, admin.id ])
  end

  it "publishes on an admin release even while publishing is off" do
    first = run_with(security: true)
    finish(first, described_class.decide!(first))
    described_class.release!(topic, by: admin)
    expect(first.reload.released_at).to be_present
    expect(Triage::BotNote.new(topic).note).to be_present
  end

  it "publishes a later run of a held thread only after clear" do
    commit = create(:commit)
    sec = create(:triage_run, topic:, held: "security", verdict: "needs_info", repro_status: "unclear", created_at: 2.days.ago,
                              result: triage_result("verdict" => "needs_info", "impact" => nil))
    TriageHold.create!(topic:, reason: "security", triage_run_id: sec.id)
    later = create(:triage_run, topic:, held: "security", verdict: "already_fixed", repro_status: "reproduced",
                                result: triage_result("verdict" => "already_fixed", "impact" => nil))
    create(:triage_commit, triage_run: later, topic:, sha: commit.sha, commit:, found_by: "bisect")
    expect(Triage::BotNote.new(topic).note).to be_nil
    expect(CommitTopic.count).to eq(0)

    described_class.clear!(topic, by: admin)
    expect(later.reload.released_at).to be_present
    expect(Triage::BotNote.new(topic).note).to be_present
    expect(CommitTopic.count).to eq(1)
  end

  it "release and clear publish the current run of a held thread" do
    %i[release! clear!].each do |action|
      t = create(:topic)
      create(:triage_hold, topic: t)
      held = create(:triage_run, topic: t, held: "security", verdict: "needs_info", repro_status: "unclear",
                                 result: triage_result("verdict" => "needs_info", "impact" => nil))
      described_class.public_send(action, t, by: admin)
      expect(held.reload).to have_attributes(released_by_id: admin.id)
      expect(TriageRun.public_current(t.id)).to eq(held)
      expect(Triage::BotNote.new(t).note).to be_present, action.to_s
    end
  end

  it "raises for release and clear without an active hold" do
    expect { described_class.release!(topic, by: admin) }.to raise_error(ArgumentError)
    expect { described_class.clear!(topic, by: admin) }.to raise_error(ArgumentError)
  end
end
