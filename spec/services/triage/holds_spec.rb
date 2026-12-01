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

  it "holds everything as dry while publishing is off" do
    expect(described_class.decide!(run_with(security: false))).to eq("dry")
    with_env("TRIAGE_PUBLISH" => "1") { expect(described_class.decide!(run_with(security: false))).to be_nil }
  end

  it "holds a security result as security even while publishing is off" do
    expect(described_class.decide!(run_with(security: true))).to eq("security")
  end

  it "holds a security result and every later run of the thread" do
    with_env("TRIAGE_PUBLISH" => "1") do
      first = run_with(security: true)
      expect(described_class.decide!(first)).to eq("security")
      expect(described_class.active(topic.id)).to have_attributes(reason: "security", triage_run_id: first.id)
      expect(described_class.decide!(run_with(security: false))).to eq("security")
      expect(TriageHold.count).to eq(1)
    end
  end

  it "holds a mechanical case as security when the result says it is not" do
    with_env("TRIAGE_PUBLISH" => "1") do
      run = run_with(security: false)
      expect(described_class.decide!(run, mechanical: true)).to eq("security")
      expect(described_class.active(topic.id)).to have_attributes(triage_run_id: run.id)
    end
  end

  it "takes the result as an argument" do
    with_env("TRIAGE_PUBLISH" => "1") do
      run = create(:triage_run, topic:, status: "claimed")
      data = triage_result("security" => { "is_security" => true, "attacker" => "a", "lacks" => "l", "gains" => "g", "reason" => "r" })
      expect(described_class.decide!(run, result: data)).to eq("security")
    end
  end

  it "ends with clear, and a cleared thread is not held again by the agent" do
    with_env("TRIAGE_PUBLISH" => "1") do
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
  end

  it "releases one hold, a later security result starts a new one" do
    with_env("TRIAGE_PUBLISH" => "1") do
      first = run_with(security: true)
      first.update!(status: "done", held: described_class.decide!(first), verdict: "needs_info", repro_status: "unclear")
      described_class.release!(topic, by: admin)
      expect(described_class.active(topic.id)).to be_nil
      expect(TriageHold.sole).to have_attributes(decision: "released", decided_by_id: admin.id)
      expect(described_class.decide!(run_with(security: true))).to eq("security")
      expect(TriageHold.count).to eq(2)
    end
  end

  it "release publishes the current run only and leaves earlier held runs held" do
    with_env("TRIAGE_PUBLISH" => "1") do
      first = run_with(security: true, created_at: 2.days.ago)
      finish(first, described_class.decide!(first))
      second = run_with(security: false)
      finish(second, described_class.decide!(second))
      described_class.release!(topic, by: admin)
      expect(first.reload.released_at).to be_nil
      expect(second.reload.released_at).to be_present
      expect(Triage::BotNote.new(topic).note).to be_present
    end
  end

  it "clear releases every security-held run of the thread" do
    with_env("TRIAGE_PUBLISH" => "1") do
      first = run_with(security: true, created_at: 2.days.ago)
      finish(first, described_class.decide!(first))
      second = run_with(security: false)
      finish(second, described_class.decide!(second))
      described_class.clear!(topic, by: admin)
      expect([ first, second ].map { |r| r.reload.released_by_id }).to eq([ admin.id, admin.id ])
    end
  end

  it "publishes on an admin release even while publishing is off" do
    first = run_with(security: true)
    finish(first, described_class.decide!(first))
    described_class.release!(topic, by: admin)
    expect(first.reload.released_at).to be_present
    expect(Triage::BotNote.new(topic).note).to be_present
  end

  it "publishes no dry run while a security hold is active, and does after clear" do
    commit = create(:commit)
    sec = create(:triage_run, topic:, held: "security", verdict: "needs_info", repro_status: "unclear", created_at: 2.days.ago,
                              result: triage_result("verdict" => "needs_info", "impact" => nil))
    TriageHold.create!(topic:, reason: "security", triage_run_id: sec.id)
    dry = create(:triage_run, topic:, held: "dry", verdict: "already_fixed", repro_status: "reproduced",
                              result: triage_result("verdict" => "already_fixed", "impact" => nil))
    create(:triage_commit, triage_run: dry, topic:, sha: commit.sha, commit:, found_by: "bisect")
    expect { described_class.release_dry!(dry, by: admin) }.to raise_error(ArgumentError, /security hold/)
    expect(described_class.release_all_dry!(by: admin)).to eq(0)
    expect(dry.reload.released_at).to be_nil
    expect(Triage::BotNote.new(topic).note).to be_nil
    expect(CommitTopic.count).to eq(0)

    described_class.clear!(topic, by: admin)
    expect(dry.reload.released_at).to be_present
    expect(Triage::BotNote.new(topic).note).to be_present
    expect(CommitTopic.count).to eq(1)
  end

  it "releases no dry run of a thread under a security hold, also not an older one" do
    old = create(:triage_run, topic:, held: "dry", verdict: "confirmed_bug", repro_status: "reproduced", impact: "high", has_test: true,
                              created_at: 2.days.ago, result: triage_result)
    create(:triage_file, triage_run: old, name: "test.patch", kind: "test_patch", body: "EXPLOIT")
    sec = create(:triage_run, topic:, held: "security", result: triage_result)
    create(:triage_hold, topic:, triage_run_id: sec.id)
    expect(described_class.release_all_dry!(by: admin)).to eq(0)
    expect { described_class.release_dry!(old, by: admin) }.to raise_error(ArgumentError)
    expect(old.reload.released_at).to be_nil
    expect(TriageRun.public_current(topic.id)).to be_nil
    expect(Triage::BotNote.new(topic).note).to be_nil
  end

  it "leaves a dry run unreleased when publishing it fails, and goes on with the others" do
    dry = create(:triage_run, topic:, held: "dry", verdict: "needs_info", repro_status: "unclear", result: triage_result("verdict" => "needs_info", "impact" => nil))
    other = create(:triage_run, held: "dry", verdict: "needs_info", repro_status: "unclear", result: triage_result("verdict" => "needs_info", "impact" => nil))
    allow(Triage::Publisher).to receive(:call).and_call_original
    allow(Triage::Publisher).to receive(:call).with(having_attributes(id: dry.id)).and_raise("boom")
    expect { described_class.release_dry!(dry, by: admin) }.to raise_error(RuntimeError, "boom")
    expect(dry.reload.released_at).to be_nil
    expect(described_class.release_all_dry!(by: admin)).to eq(1)
    expect(dry.reload.released_at).to be_nil
    expect(other.reload.released_at).to be_present
    expect(Triage::BotNote.new(other.topic).note).to be_present
  end

  it "release and clear publish a current run held as dry under a moved hold" do
    %i[release! clear!].each do |action|
      t = create(:topic)
      create(:triage_hold, topic: t)
      dry = create(:triage_run, topic: t, held: "dry", verdict: "needs_info", repro_status: "unclear",
                                result: triage_result("verdict" => "needs_info", "impact" => nil))
      described_class.public_send(action, t, by: admin)
      expect(dry.reload).to have_attributes(released_by_id: admin.id)
      expect(TriageRun.public_current(t.id)).to eq(dry)
      expect(Triage::BotNote.new(t).note).to be_present, action.to_s
    end
  end

  it "raises for release and clear without an active hold" do
    expect { described_class.release!(topic, by: admin) }.to raise_error(ArgumentError)
    expect { described_class.clear!(topic, by: admin) }.to raise_error(ArgumentError)
  end

  it "releases dry runs in bulk and never a security hold" do
    dry = create(:triage_run, held: "dry", verdict: "needs_info", repro_status: "unclear", result: triage_result("verdict" => "needs_info", "impact" => nil))
    sec = create(:triage_run, held: "security")
    expect(described_class.release_all_dry!(by: admin)).to eq(1)
    expect(dry.reload.released_at).to be_present
    expect(sec.reload.released_at).to be_nil
    expect(Triage::BotNote.new(dry.topic).note).to be_present
    expect(Triage::BotNote.new(sec.topic).note).to be_nil
  end

  it "releases one dry run, not twice, and not a security run" do
    dry = create(:triage_run, topic:, held: "dry", verdict: "needs_info", repro_status: "unclear", result: triage_result("verdict" => "needs_info", "impact" => nil))
    described_class.release_dry!(dry, by: admin)
    expect(dry.reload).to have_attributes(released_by_id: admin.id)
    expect { described_class.release_dry!(dry, by: admin) }.to raise_error(ArgumentError)
    sec = create(:triage_run, held: "security")
    expect { described_class.release_dry!(sec, by: admin) }.to raise_error(ArgumentError)
    expect(sec.reload.released_at).to be_nil
  end

  it "does not publish a released dry run that is not the current one" do
    old = create(:triage_run, topic:, held: "dry", verdict: "needs_info", repro_status: "unclear", created_at: 2.days.ago,
                              result: triage_result("verdict" => "needs_info", "impact" => nil))
    create(:triage_run, topic:, held: "dry", verdict: "needs_info", repro_status: "unclear", result: triage_result("verdict" => "needs_info", "impact" => nil))
    described_class.release_dry!(old, by: admin)
    expect(Triage::BotNote.new(topic).note).to be_nil
  end
end
