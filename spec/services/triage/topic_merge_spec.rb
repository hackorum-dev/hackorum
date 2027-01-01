require "rails_helper"

RSpec.describe Triage::TopicMerge do
  before { Triage::Setup.call! }

  def pairs
    TriageLink.all.map { |l| [ l.topic_id, l.other_topic_id ] }
  end

  describe "dismissals" do
    let(:admin) { create(:user, admin: true) }

    [ "target without triage", "target with triage" ].each do |kind|
      it "move to the target when the #{kind}" do
        source, target, x, y, z = create_list(:topic, 5)
        create(:triage_run, topic: source)
        create(:triage_run, topic: target) if kind == "target with triage"
        commit = create(:commit)
        Triage::Dismissals.dismiss_link!(source.id, x.id, by: admin)
        Triage::Dismissals.dismiss_link!(y.id, source.id, by: admin)
        Triage::Dismissals.dismiss_link!(source.id, target.id, by: admin)
        Triage::Dismissals.dismiss_link!(target.id, z.id, by: admin)
        Triage::Dismissals.dismiss_link!(source.id, z.id, by: admin)
        TriageDismissal.create!(topic: source, commit: commit)
        described_class.call(source:, target:)
        expect(TriageDismissal.where.not(commit_id: nil).pluck(:topic_id, :commit_id)).to eq([ [ target.id, commit.id ] ])
        expect(TriageDismissal.where(commit_id: nil).map { |d| [ d.topic_id, d.other_topic_id ] })
          .to match_array([ [ target.id, x.id ].sort, [ target.id, y.id ].sort, [ target.id, z.id ].sort ])
        expect(TriageDismissal.link_dismissed?(target.id, x.id)).to be(true)
        expect(TriageDismissal.link_dismissed?(y.id, target.id)).to be(true)
      end
    end
  end

  describe "target without triage" do
    it "moves runs, checks, commits and requests and re-points links" do
      source, target, third = create(:topic), create(:topic), create(:topic)
      run = create(:triage_run, topic: source, result: triage_result)
      create(:triage_check, triage_run: run, topic: source)
      create(:triage_commit, triage_run: run, topic: source)
      TriageLink.upsert_pair!(source.id, third.id, evidence: "judged", source: "agent")
      TriageLink.upsert_pair!(source.id, target.id, evidence: "judged", source: "agent")
      Triage::Queue.requeue!(source)
      described_class.call(source:, target:)
      expect(run.reload.topic_id).to eq(target.id)
      expect(TriageCheck.pluck(:topic_id) + TriageCommit.pluck(:topic_id)).to eq([ target.id, target.id ])
      expect(pairs).to eq([ [ target.id, third.id ].sort ])
      expect(TriageRequest.open.pluck(:topic_id)).to eq([ target.id ])
    end

    it "keeps the stronger evidence of a pair that exists already" do
      source, target, third = create(:topic), create(:topic), create(:topic)
      create(:triage_run, topic: source)
      TriageLink.upsert_pair!(source.id, third.id, evidence: "same_fix", source: "server")
      TriageLink.upsert_pair!(target.id, third.id, evidence: "judged", source: "agent")
      described_class.call(source:, target:)
      expect(TriageLink.count).to eq(1)
      expect(TriageLink.first.evidence).to eq("same_fix")
      expect(pairs).to eq([ [ target.id, third.id ].sort ])
    end

    it "keeps the target's stronger link" do
      source, target, third = create(:topic), create(:topic), create(:topic)
      TriageLink.upsert_pair!(source.id, third.id, evidence: "judged", source: "agent")
      TriageLink.upsert_pair!(target.id, third.id, evidence: "same_fix", source: "server")
      described_class.call(source:, target:)
      expect(TriageLink.pluck(:evidence)).to eq([ "same_fix" ])
    end

    it "keeps one open request" do
      source, target = create(:topic), create(:topic)
      create(:triage_request, topic: source)
      create(:triage_request, topic: target)
      described_class.call(source:, target:)
      expect(TriageRequest.pluck(:topic_id)).to eq([ target.id ])
    end

    it "moves closed requests" do
      source, target = create(:topic), create(:topic)
      run = create(:triage_run, topic: source)
      create(:triage_request, topic: source, triage_run: run)
      described_class.call(source:, target:)
      expect(TriageRequest.pluck(:topic_id)).to eq([ target.id ])
    end

    it "moves holds and keeps a cleared decision" do
      source, target = create(:topic), create(:topic)
      create(:triage_hold, topic: source, decision: "cleared", decided_at: 1.day.ago)
      create(:triage_hold, topic: source)
      described_class.call(source:, target:)
      expect(TriageHold.pluck(:topic_id).uniq).to eq([ target.id ])
      expect(Triage::Holds.cleared?(target.id)).to be(true)
      expect(Triage::Holds.active(target.id)).to be_present
    end

    it "drops the source's active hold when the target has one" do
      source, target = create(:topic), create(:topic)
      create(:triage_hold, topic: source)
      mine = create(:triage_hold, topic: target)
      described_class.call(source:, target:)
      expect(TriageHold.all).to eq([ mine ])
    end

    it "destroys the moved bot notes when the target has an active hold of its own" do
      source, target = create(:topic), create(:topic)
      create(:triage_hold, topic: target)
      Triage::BotNote.new(source).write!(tags: %w[reproduced], text: "x")
      ids = described_class.bot_note_ids(source)
      Note.where(id: ids).update_all(topic_id: target.id)
      described_class.call(source:, target:, source_bot_note_ids: ids)
      expect(Note.where(id: ids)).to be_empty
    end

    it "keeps the moved bot note" do
      source, target = create(:topic), create(:topic)
      Triage::BotNote.new(source).write!(tags: %w[reproduced], text: "x")
      ids = described_class.bot_note_ids(source)
      Note.where(id: ids).update_all(topic_id: target.id)
      described_class.call(source:, target:, source_bot_note_ids: ids)
      expect(Note.where(id: ids).count).to eq(1)
    end
  end

  describe "target with triage" do
    it "keeps the target's triage and drops the source's" do
      source, target = create(:topic), create(:topic)
      run = create(:triage_run, topic: source)
      create(:triage_check, triage_run: run, topic: source)
      create(:triage_commit, triage_run: run, topic: source)
      create(:triage_file, triage_run: run)
      kept = create(:triage_run, topic: target)
      described_class.call(source:, target:)
      expect(TriageRun.all).to eq([ kept ])
      expect([ TriageCheck, TriageCommit, TriageFile ].map(&:count)).to eq([ 0, 0, 0 ])
    end

    it "writes the kept note again with the values a person gave the source" do
      Triage::Setup.call!
      Classify::Setup.call!
      source, target = create(:topic), create(:topic)
      run = create(:triage_run, topic: target, verdict: "confirmed_bug", impact: "high", result: triage_result)
      state = create(:bug_state, topic: target, triage_run: run, impact: "high", summary: "The server crashes.")
      Triage::Publisher.call(run)
      create(:bug_state, topic: source, verdict: "needs_info", impact: nil, effect: nil, human: true)
      TopicMergeService.new(source_topic: source, target_topic: target, merged_by: create(:user, admin: true)).call
      expect(state.reload.verdict).to eq("needs_info")
      note = Note.active.where(topic_id: target.id, author: Triage.bot_user).sole
      expect(note.body).to include("The server crashes.")
      expect(note.note_tags.pluck(:tag)).to include("needs-info").and(satisfy { |tags| (tags & %w[confirmed-bug impact-high]).empty? })
    end

    it "inherits into a target whose runs all failed" do
      source, target = create(:topic), create(:topic)
      good = create(:triage_run, topic: source, result: triage_result)
      failed = create(:triage_run, topic: target, status: "failed")
      timeout = create(:triage_run, topic: target, status: "timeout", created_at: 1.minute.from_now)
      Triage::BotNote.new(source).write!(tags: %w[reproduced], text: "x")
      ids = described_class.bot_note_ids(source)
      Note.where(id: ids).update_all(topic_id: target.id)
      described_class.call(source:, target:, source_bot_note_ids: ids)
      expect(TriageRun.where(topic_id: target.id)).to contain_exactly(good, failed, timeout)
      expect(TriageRun.current(target.id)).to eq(good)
      expect(Note.where(id: ids).count).to eq(1)
    end

    def test_owner(topic)
      run = create(:triage_run, topic:, has_test: true, created_at: 2.days.ago)
      { "test.json" => "manifest", "test.patch" => "test_patch", "debug.patch" => "debug_patch", "matrix.json" => "matrix" }.each do |name, kind|
        create(:triage_file, triage_run: run, name:, kind:, body: "#{name} body", byte_size: name.size + 5)
      end
      run
    end

    def no_bad_test_refs(*merged)
      expect(TriageRun.where("test_topic_id = topic_id")).to be_empty
      expect(TriageRun.where(test_topic_id: merged.map(&:id))).to be_empty
    end

    it "gives the reusers of the source's test their own copy" do
      source, target, third = create(:topic), create(:topic), create(:topic)
      test_owner(source)
      reuser = create(:triage_run, topic: target, has_test: true, test_topic_id: source.id)
      create(:triage_file, triage_run: reuser, name: "matrix.json", kind: "matrix")
      other = create(:triage_run, topic: third, has_test: true, test_topic_id: source.id)
      described_class.call(source:, target:)
      [ reuser, other ].each do |run|
        expect(run.reload).to have_attributes(test_topic_id: nil, has_test: true)
        expect(run.files.where.not(name: "matrix.json").pluck(:name, :kind, :body))
          .to contain_exactly([ "test.json", "manifest", "test.json body" ], [ "test.patch", "test_patch", "test.patch body" ],
                              [ "debug.patch", "debug_patch", "debug.patch body" ])
      end
      expect(TriageFile.where(triage_run_id: TriageRun.where(topic_id: source.id).select(:id))).to be_empty
      no_bad_test_refs(source)
    end

    it "gives no copy of a held source's test to other threads" do
      source, target, third = create(:topic), create(:topic), create(:topic)
      test_owner(source).update!(held: "security")
      create(:triage_hold, topic: source)
      create(:triage_run, topic: target)
      other = create(:triage_run, topic: third, has_test: true, test_topic_id: source.id)
      create(:triage_file, triage_run: other, name: "matrix.json", kind: "matrix")
      described_class.call(source:, target:)
      expect(other.reload).to have_attributes(test_topic_id: nil, has_test: false)
      expect(other.files.where(name: %w[test.json test.patch debug.patch])).to be_empty
      expect(Triage::Holds.active(target.id)).to be_present
      no_bad_test_refs(source)
    end

    it "gives the target a copy of a held source's test" do
      source, target = create(:topic), create(:topic)
      test_owner(source).update!(held: "security")
      create(:triage_hold, topic: source)
      reuser = create(:triage_run, topic: target, has_test: true, test_topic_id: source.id)
      described_class.call(source:, target:)
      expect(reuser.reload).to have_attributes(test_topic_id: nil, has_test: true)
      expect(reuser.files.pluck(:name)).to contain_exactly("test.json", "test.patch", "debug.patch")
      expect(Triage::Holds.active(target.id)).to be_present
    end

    it "gives no copy to other threads when the source's test run is still held" do
      source, target, third = create(:topic), create(:topic), create(:topic)
      test_owner(source).update!(held: "security")
      create(:triage_run, topic: target)
      other = create(:triage_run, topic: third, has_test: true, test_topic_id: source.id)
      described_class.call(source:, target:)
      expect(other.reload).to have_attributes(test_topic_id: nil, has_test: false)
      expect(other.files).to be_empty
    end

    it "drops the test of reusers when the source's test has no patch" do
      source, target, third = create(:topic), create(:topic), create(:topic)
      create(:triage_run, topic: source, has_test: true)
      create(:triage_run, topic: target)
      other = create(:triage_run, topic: third, has_test: true, test_topic_id: source.id)
      described_class.call(source:, target:)
      expect(other.reload).to have_attributes(test_topic_id: nil, has_test: false)
      expect(other.files).to be_empty
    end

    it "deletes links of the source on either side and nils dangling run references" do
      source, target, third = create(:topic), create(:topic), create(:topic)
      run = create(:triage_run, topic: source)
      create(:triage_run, topic: target)
      TriageLink.upsert_pair!(source.id, third.id, evidence: "judged", source: "agent", run:)
      TriageLink.upsert_pair!(target.id, third.id, evidence: "judged", source: "agent", run:)
      create(:triage_hold, topic: third, triage_run: run, decision: "cleared", decided_at: 1.day.ago)
      described_class.call(source:, target:)
      expect(pairs).to eq([ [ target.id, third.id ].sort ])
      expect(TriageLink.first.triage_run_id).to be_nil
      expect(TriageHold.first.triage_run_id).to be_nil
    end

    it "deletes requests tied to runs and open ones together" do
      source, target = create(:topic), create(:topic)
      create(:triage_run, topic: target)
      r1, r2 = create_list(:triage_run, 2, topic: source)
      create(:triage_request, topic: source, triage_run: r1)
      create(:triage_request, topic: source, triage_run: r2)
      expect { described_class.call(source:, target:) }.not_to raise_error
      expect(TriageRequest.where(topic_id: source.id)).to be_empty
    end

    it "deletes a closed request next to an open one" do
      source, target = create(:topic), create(:topic)
      create(:triage_run, topic: target)
      run = create(:triage_run, topic: source)
      create(:triage_request, topic: source, triage_run: run)
      create(:triage_request, topic: source)
      expect { described_class.call(source:, target:) }.not_to raise_error
      expect(TriageRequest.where(topic_id: source.id)).to be_empty
    end

    it "carries an active security hold to the target" do
      source, target = create(:topic), create(:topic)
      create(:triage_run, topic: target)
      create(:triage_hold, topic: source)
      create(:triage_hold, topic: source, decision: "released", decided_at: 1.day.ago)
      described_class.call(source:, target:)
      expect(TriageHold.pluck(:topic_id)).to eq([ target.id ])
      expect(Triage::Holds.active(target.id)).to be_present
    end

    it "drops the source's active hold when the target has one" do
      source, target = create(:topic), create(:topic)
      create(:triage_run, topic: target)
      create(:triage_hold, topic: source)
      mine = create(:triage_hold, topic: target)
      described_class.call(source:, target:)
      expect(TriageHold.all).to eq([ mine ])
    end

    it "destroys the moved bot notes" do
      source, target = create(:topic), create(:topic)
      create(:triage_run, topic: target)
      Triage::BotNote.new(source).write!(tags: %w[reproduced], text: "x")
      ids = described_class.bot_note_ids(source)
      Note.where(id: ids).update_all(topic_id: target.id)
      described_class.call(source:, target:, source_bot_note_ids: ids)
      expect(Note.where(id: ids)).to be_empty
    end
  end

  it "points other topics' tests at an inheriting target, and makes the target the owner" do
    source, target, other = create_list(:topic, 3)
    own = create(:triage_run, topic: source, has_test: true, created_at: 2.days.ago)
    create(:triage_file, triage_run: own, name: "test.patch", kind: "test_patch")
    a = create(:triage_run, topic: other, has_test: true, test_topic: source)
    back = create(:triage_run, topic: source, has_test: true, test_topic: target, created_at: 1.day.ago)
    create(:triage_file, triage_run: back, name: "test.patch", kind: "test_patch")
    no_patch = create(:triage_run, topic: source, has_test: true, test_topic: target)
    described_class.call(source:, target:)
    expect(a.reload.test_topic_id).to eq(target.id)
    expect(back.reload).to have_attributes(test_topic_id: nil, has_test: true)
    expect(no_patch.reload).to have_attributes(test_topic_id: nil, has_test: false)
    expect(own.reload).to have_attributes(test_topic_id: nil, has_test: true)
    expect(TriageRun.current(target.id)).to eq(no_patch)
    expect(TriageRun.where("test_topic_id = topic_id")).to be_empty
    expect(TriageRun.where(test_topic_id: source.id)).to be_empty
  end

  it "queues nothing" do
    source, target = create(:topic), create(:topic)
    create(:triage_run, topic: source)
    expect { described_class.call(source:, target:) }.not_to change(TriageRequest, :count)
  end
end
