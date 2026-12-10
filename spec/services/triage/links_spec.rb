require "rails_helper"

RSpec.describe Triage::Links do
  def triaged(crash: nil, fix: nil, fix_by: "bisect", introduced: nil, **attrs)
    run = create(:triage_run, result: triage_result, **attrs)
    create(:triage_check, triage_run: run, topic: run.topic, signature: { "checks" => [], "crash" => crash, "diff_sha" => nil, "excerpt" => "" }) if crash
    create(:triage_commit, triage_run: run, topic: run.topic, role: "fix", sha: fix, found_by: fix_by) if fix
    create(:triage_commit, triage_run: run, topic: run.topic, role: "introduced", sha: introduced) if introduced
    run
  end

  def same_as(run, evidence = "judged")
    triage_result("same_as" => [ { "topic_id" => run.topic_id, "evidence" => evidence, "reason" => "r" } ])
  end

  it "links threads with the same bisect-confirmed fix, whichever came first" do
    a = triaged(fix: "a" * 40)
    b = triaged(fix: "a" * 40)
    triaged(fix: "a" * 40, fix_by: "agent")
    links = described_class.sync!(b)
    expect(links.map { |l| [ l.evidence, l.source, l.other(b.topic_id) ] }).to eq([ [ "same_fix", "server", a.topic_id ] ])
    expect(links.sole.details).to eq({ "sha" => "a" * 40 })
    expect(described_class.sync!(a).map(&:id)).to eq(links.map(&:id))
  end

  it "links on an equal assert, not on an equal signal" do
    a = triaged(crash: "assert: BufferIsValid(buf)", introduced: "c" * 40)
    b = triaged(crash: "assert: BufferIsValid(buf)", introduced: "c" * 40)
    triaged(crash: "signal: 11")
    c = triaged(crash: "signal: 11")
    expect(described_class.sync!(b).sole).to have_attributes(evidence: "same_signature", details: { "assert" => "assert: BufferIsValid(buf)", "introduced_same" => true })
    expect(described_class.sync!(c)).to be_empty
    expect(TriageLink.for_topic(a.topic_id).count).to eq(1)
  end

  it "notes when the introducing commits differ" do
    triaged(crash: "assert: x", introduced: "c" * 40)
    b = triaged(crash: "assert: x", introduced: "d" * 40)
    expect(described_class.sync!(b).sole.details).to eq({ "assert" => "assert: x", "introduced_same" => false })
  end

  it "takes the agent's links, trusting same_test only for the reused test" do
    owner = triaged(has_test: true)
    other = triaged
    run = create(:triage_run, test_topic_id: owner.topic_id,
                              result: triage_result("same_as" => [ { "topic_id" => other.topic_id, "evidence" => "same_test", "reason" => "looks alike" },
                                                                   { "topic_id" => 0, "evidence" => "judged", "reason" => "gone" } ]))
    links = described_class.sync!(run)
    expect(links.map { |l| [ l.other(run.topic_id), l.evidence ] }).to match_array([ [ owner.topic_id, "same_test" ], [ other.topic_id, "judged" ] ])
    expect(links.find { |l| l.evidence == "judged" }.details).to eq({ "reason" => "looks alike" })
  end

  it "ignores older runs of the other thread" do
    old = triaged(fix: "a" * 40, created_at: 2.days.ago)
    create(:triage_run, topic: old.topic, result: triage_result)
    expect(described_class.sync!(triaged(fix: "a" * 40))).to be_empty
  end

  it "sees a mechanical link to a held thread" do
    held = triaged(crash: "assert: x")
    create(:triage_hold, topic: held.topic)
    judged = triaged
    run = triaged(crash: "assert: x", result: triage_result("same_as" => [ { "topic_id" => judged.topic_id, "evidence" => "judged", "reason" => "r" } ]))
    expect(described_class.mechanical_to_held?(described_class.sync!(run))).to be(true)
    create(:triage_hold, topic: judged.topic)
    other = triaged(result: triage_result("same_as" => [ { "topic_id" => judged.topic_id, "evidence" => "judged", "reason" => "r" } ]))
    expect(described_class.mechanical_to_held?(described_class.sync!(other))).to be(false)
  end

  it "skips a merged other topic, the own topic and a topic without a run" do
    merged = triaged(fix: "a" * 40)
    merged.topic.update!(merged_into_topic_id: create(:topic).id)
    bare = create(:topic)
    run = triaged(fix: "a" * 40, result: triage_result("same_as" => [
      { "topic_id" => merged.topic_id, "evidence" => "judged", "reason" => "r" },
      { "topic_id" => bare.id, "evidence" => "judged", "reason" => "r" }
    ]))
    run.update!(result: run.result.merge("same_as" => run.result["same_as"] + [ { "topic_id" => run.topic_id, "evidence" => "judged", "reason" => "r" } ]))
    expect(described_class.sync!(run)).to be_empty
    expect(TriageLink.count).to eq(0)
  end

  it "returns a pair found by several rules once, with the strongest evidence" do
    other = triaged(fix: "a" * 40, crash: "assert: x")
    run = triaged(fix: "a" * 40, crash: "assert: x", result: same_as(other))
    links = described_class.sync!(run)
    expect(links.sole).to have_attributes(evidence: "same_fix")
    expect(TriageLink.count).to eq(1)
  end

  it "orders links by rule: test, agent, fix, signature" do
    owner = triaged(has_test: true)
    judged = triaged
    fixed = triaged(fix: "a" * 40)
    asserted = triaged(crash: "assert: x")
    run = triaged(fix: "a" * 40, crash: "assert: x", test_topic_id: owner.topic_id, result: same_as(judged))
    expect(described_class.sync!(run).map { |l| [ l.other(run.topic_id), l.evidence ] })
      .to eq([ [ owner.topic_id, "same_test" ], [ judged.topic_id, "judged" ], [ fixed.topic_id, "same_fix" ], [ asserted.topic_id, "same_signature" ] ])
  end

  it "does not downgrade an existing stronger link" do
    other = triaged(fix: "a" * 40)
    run = triaged(fix: "a" * 40, result: same_as(other))
    described_class.sync!(run)
    TriageCommit.where(triage_run: run).destroy_all
    expect(described_class.sync!(run).sole.evidence).to eq("same_fix")
    expect(TriageLink.sole.evidence).to eq("same_fix")
  end

  it "uses the given result and test owner over the stored ones" do
    other = triaged
    owner = triaged(has_test: true)
    run = create(:triage_run, result: triage_result)
    links = described_class.sync!(run, result: same_as(other), test_topic_id: owner.topic_id)
    expect(links.map(&:evidence)).to eq(%w[same_test judged])
  end

  describe "same fix by commit" do
    def fixed_at(commit, sha = commit.sha)
      run = create(:triage_run, result: triage_result)
      create(:triage_commit, triage_run: run, topic: run.topic, role: "fix", sha:, found_by: "bisect", commit:)
      run
    end

    it "matches a short and a full sha of one commit" do
      commit = create(:commit, sha: "a" * 40)
      a = fixed_at(commit)
      b = fixed_at(commit, "a" * 12)
      expect(described_class.sync!(b).sole).to have_attributes(evidence: "same_fix", details: { "sha" => commit.sha })
      expect(described_class.sync!(b).sole.other(b.topic_id)).to eq(a.topic_id)
    end

    it "matches a back-patch with its master original" do
      master = create(:commit, sha: "a" * 40)
      back = create(:commit, sha: "b" * 40, cherry_picked_from_sha: master.sha)
      a = fixed_at(master)
      b = fixed_at(back)
      expect(described_class.sync!(b).sole).to have_attributes(evidence: "same_fix", details: { "sha" => master.sha })
      expect(described_class.sync!(b).sole.other(b.topic_id)).to eq(a.topic_id)
    end

    it "does not match two different commits" do
      fixed_at(create(:commit, sha: "a" * 40))
      expect(described_class.sync!(fixed_at(create(:commit, sha: "b" * 40)))).to be_empty
    end
  end

  describe ".matches_held?" do
    it "sees an assert of an older run of a held thread" do
      old = triaged(crash: "assert: x", created_at: 2.days.ago)
      create(:triage_hold, topic: old.topic)
      create(:triage_run, topic: old.topic, result: triage_result)
      run = triaged(crash: "assert: x")
      expect(described_class.sync!(run)).to be_empty
      expect(described_class.matches_held?(run)).to be(true)
      expect(described_class.matches_held?(triaged(crash: "assert: y"))).to be(false)
      expect(described_class.matches_held?(triaged(crash: "assert: x", topic: old.topic))).to be(false)
    end

    it "sees a fix of an older run of a held thread, by commit" do
      master = create(:commit, sha: "a" * 40)
      old = triaged(created_at: 2.days.ago)
      create(:triage_commit, triage_run: old, topic: old.topic, role: "fix", sha: master.sha, found_by: "bisect", commit: master)
      create(:triage_hold, topic: old.topic)
      create(:triage_run, topic: old.topic, result: triage_result)
      back = create(:commit, sha: "b" * 40, cherry_picked_from_sha: master.sha)
      run = triaged
      create(:triage_commit, triage_run: run, topic: run.topic, role: "fix", sha: back.sha, found_by: "bisect", commit: back)
      expect(described_class.matches_held?(run)).to be(true)
      TriageHold.update_all(decided_at: Time.current, decision: "released")
      expect(described_class.matches_held?(run)).to be(false)
    end
  end

  describe "mechanical match against a held thread" do
    it "counts when the held thread also owns the reused test" do
      held = triaged(crash: "assert: x", has_test: true)
      create(:triage_hold, topic: held.topic)
      run = triaged(crash: "assert: x", test_topic_id: held.topic_id)
      links = described_class.sync!(run)
      expect(links.sole.evidence).to eq("same_test")
      expect(described_class.mechanical_to_held?(links)).to be(true)
    end

    it "counts when an earlier run stored a stronger link to the held thread" do
      held = triaged(crash: "assert: x")
      create(:triage_hold, topic: held.topic)
      first = triaged
      TriageLink.upsert_pair!(first.topic_id, held.topic_id, evidence: "same_test", source: "agent")
      run = triaged(crash: "assert: x", topic: first.topic)
      links = described_class.sync!(run)
      expect(links.sole.evidence).to eq("same_test")
      expect(described_class.mechanical_to_held?(links)).to be(true)
    end

    it "does not count an old mechanical link this run did not match" do
      held = triaged(crash: "assert: x")
      create(:triage_hold, topic: held.topic)
      first = triaged
      TriageLink.upsert_pair!(first.topic_id, held.topic_id, evidence: "same_signature", source: "server")
      run = triaged(crash: "assert: y", topic: first.topic, result: same_as(held))
      links = described_class.sync!(run)
      expect(links.sole.evidence).to eq("same_signature")
      expect(described_class.mechanical_to_held?(links)).to be(false)
    end
  end

  describe "bug log" do
    it "writes one llm_link row on a reviewed thread without endorsing or notifying" do
      other = triaged(fix: "a" * 40)
      state = create(:bug_state, topic: other.topic, human: true, endorsement_count: 1)
      alice = create(:user)
      create(:wiki_edit, topic: other.topic, user: alice, kind: "agree")
      run = triaged(fix: "a" * 40)
      expect { described_class.sync!(run) }.not_to change(Activity, :count)
      rows = WikiEdit.where(topic_id: other.topic_id, kind: "llm_link")
      expect(rows.sole.diff).to eq({ "other_topic_id" => run.topic_id, "evidence" => "same_fix" })
      expect(rows.sole.user_id).to be_nil
      expect(state.reload.endorsement_count).to eq(1)
      expect(WikiEdit.where(topic_id: run.topic_id)).to be_empty
    end

    it "logs nothing when the links did not change" do
      other = triaged(fix: "a" * 40)
      create(:bug_state, topic: other.topic)
      run = triaged(fix: "a" * 40)
      described_class.sync!(run)
      expect { described_class.sync!(run) }.not_to change(WikiEdit, :count)
    end
  end
end
