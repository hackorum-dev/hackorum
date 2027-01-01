require "rails_helper"

RSpec.describe Triage::Queue do
  it "takes open bug threads newest activity first" do
    old = bug_thread(last_at: 30.days.ago)
    recent = bug_thread(last_at: 1.hour.ago)
    bug_thread(tags: %w[bug not-a-bug])
    bug_thread(tags: %w[feature minor])
    expect(described_class.phase_scope("first").to_a).to eq([ recent, old ])
    expect(described_class.next).to eq([ recent, "first" ])
  end

  it "skips threads with a linked commit, with any triage run, and merged ones" do
    with_commit = bug_thread
    create(:commit_topic, topic: with_commit)
    failed = bug_thread
    create(:triage_run, topic: failed, status: "failed")
    merged = bug_thread
    merged.update!(merged_into_topic_id: bug_thread.id)
    expect(described_class.phase_scope("first")).not_to include(with_commit, failed, merged)
  end

  it "does not pick a thread again because it got new messages" do
    topic = bug_thread
    create(:triage_run, topic:, status: "done")
    create(:message, topic:)
    expect(described_class.next).to be_nil
  end

  it "serves requests first, once" do
    done = bug_thread
    create(:triage_run, topic: done, status: "done")
    fresh = bug_thread
    described_class.requeue!(done)
    described_class.requeue!(done)
    expect(TriageRequest.open.count).to eq(1)
    expect(described_class.next).to eq([ done, "requeue" ])
    create(:triage_run, topic: done, status: "claimed", phase: "requeue")
    expect(described_class.next).to eq([ fresh, "first" ])
  end

  describe "who called it a bug" do
    def run_says(topic, **attrs)
      ClassificationRun.where(topic_id: topic.id).update_all(attrs)
    end

    def first = described_class.phase_scope("first").to_a
    def waiting = described_class.waiting_for_admin.to_a

    it "takes a thread if the current values and the run say bug" do
      topic = bug_thread
      run_says(topic, not_a_bug: nil)
      expect([ first, waiting ]).to eq([ [ topic ], [] ])
    end

    it "takes no thread that only a person called a bug" do
      no_run = bug_thread
      ClassificationState.where(topic_id: no_run.id).update_all(classification_run_id: nil)
      other_kind = bug_thread(last_at: 2.days.ago)
      run_says(other_kind, kind: "refactor")
      not_a_bug = bug_thread(last_at: 3.days.ago)
      run_says(not_a_bug, not_a_bug: true)
      failed = bug_thread(last_at: 4.days.ago)
      run_says(failed, status: "failed")
      expect([ first, waiting ]).to eq([ [], [ no_run, other_kind, not_a_bug, failed ] ])
    end

    it "takes a thread again when it is changed back to bug" do
      topic = bug_thread
      user = create(:user)
      review = ->(kind) { Classify::Review.new(topic:, user:).save!(lock_version: nil, attrs: { "kind" => kind }, node: nil) }
      review.call("refactor")
      expect([ first, waiting ]).to eq([ [], [] ])
      review.call("bug")
      expect([ first, waiting ]).to eq([ [ topic ], [] ])
    end

    it "does not queue a thread because an admin edits it" do
      topic = bug_thread(tags: %w[refactor])
      Classify::Review.new(topic:, user: create(:user, admin: true)).save!(lock_version: nil, attrs: { "kind" => "bug" }, node: nil)
      expect([ first, waiting ]).to eq([ [], [ topic ] ])
    end

    it "does not wait for an admin with a run, a commit, an open request or a merge" do
      threads = Array.new(4) { bug_thread }
      ClassificationState.update_all(classification_run_id: nil)
      create(:triage_run, topic: threads[0], status: "failed")
      create(:commit_topic, topic: threads[1])
      described_class.requeue!(threads[2])
      threads[3].update!(merged_into_topic_id: create(:topic).id)
      expect(waiting).to eq([])
    end
  end

  it "serves the oldest request first" do
    a = bug_thread
    b = bug_thread
    described_class.requeue!(b)
    described_class.requeue!(a)
    expect(described_class.phase_scope("requeue").to_a).to eq([ b, a ])
  end

  it "serves a requested thread that is out of scope" do
    topic = bug_thread
    create(:commit_topic, topic:)
    described_class.requeue!(topic)
    expect(described_class.next).to eq([ topic, "requeue" ])
  end

  it "refuses to requeue a merged thread" do
    topic = bug_thread
    topic.update!(merged_into_topic_id: bug_thread.id)
    expect { described_class.requeue!(topic) }.to raise_error(ArgumentError)
  end

  it "counts remaining, claimed and done per phase" do
    bug_thread
    done = bug_thread
    create(:triage_run, topic: done, status: "done", phase: "first")
    create(:triage_run, topic: bug_thread, status: "claimed", phase: "requeue")
    expect(described_class.counts).to eq(
      "requeue" => { remaining: 0, claimed: 1, done: 0 },
      "first" => { remaining: 1, claimed: 0, done: 1 }
    )
  end

  it "frees stale claims on sweep" do
    topic = bug_thread
    run = create(:triage_run, topic:, status: "claimed", phase: "first", claimed_at: 2.hours.ago)
    expect(described_class.next).to be_nil
    described_class.sweep!
    expect(TriageRun.exists?(run.id)).to be(false)
    expect(described_class.next).to eq([ topic, "first" ])
  end

  it "reopens a request when its stale claim is swept" do
    topic = bug_thread
    request = described_class.requeue!(topic)
    run = create(:triage_run, topic:, status: "claimed", phase: "requeue", claimed_at: 2.hours.ago)
    request.update!(triage_run: run)
    described_class.sweep!
    expect(described_class.next).to eq([ topic, "requeue" ])
  end

  describe ".requeue_failed!" do
    it "deletes failed and timed out runs, optionally of one topic" do
      a, b = create_list(:topic, 2)
      create(:triage_run, topic: a, status: "failed")
      create(:triage_run, topic: b, status: "timeout")
      done = create(:triage_run, topic: b)
      expect(described_class.requeue_failed!(a.id)).to eq(1)
      expect(TriageRun.where(topic_id: b.id).count).to eq(2)
      expect(described_class.requeue_failed!).to eq(1)
      expect(TriageRun.all).to eq([ done ])
    end

    it "offers a topic with failed requeue runs once" do
      topic = create(:topic, last_message_at: 1.day.ago)
      create(:triage_run, topic:, created_at: 3.days.ago)
      2.times do
        run = create(:triage_run, topic:, status: "failed", phase: "requeue")
        create(:triage_request, topic:, triage_run: run)
      end
      expect(described_class.requeue_failed!).to eq(2)
      expect(TriageRequest.open.where(topic_id: topic.id).count).to eq(1)
      expect(TriageRequest.count).to eq(1)
      expect(described_class.next).to eq([ topic, "requeue" ])
    end

    it "queues the topics of failed runs of both phases as requests" do
      first, again = create_list(:topic, 2)
      create(:triage_run, topic: first, status: "failed", phase: "first")
      run = create(:triage_run, topic: again, status: "timeout", phase: "requeue")
      create(:triage_request, topic: again, triage_run: run)
      expect(described_class.requeue_failed!).to eq(2)
      expect(TriageRequest.open.pluck(:topic_id)).to contain_exactly(first.id, again.id)
      expect(described_class.phase_scope("requeue").to_a).to contain_exactly(first, again)
    end

    it "takes only the runs of the given failure kind" do
      refused, agent = create_list(:topic, 2)
      create(:triage_run, topic: refused, status: "failed", failure_kind: "refused")
      create(:triage_run, topic: agent, status: "failed", failure_kind: "agent")
      timed_out = create(:triage_run, topic: agent, status: "timeout")
      expect(described_class.requeue_failed!(kind: "refused")).to eq(1)
      expect(TriageRun.where(topic: refused)).to be_empty
      expect(TriageRequest.open.pluck(:topic_id)).to eq([ refused.id ])
      expect(TriageRun.where(topic: agent).count).to eq(2)
      expect(described_class.requeue_failed!(kind: "refuse")).to eq(0)
      expect(described_class.requeue_failed!(agent.id)).to eq(2)
      expect(TriageRun.exists?(timed_out.id)).to be(false)
    end

    it "does not queue a topic with a done or claimed run newer than its failed one" do
      done_later, claimed_later, failed_later = create_list(:topic, 3)
      create(:triage_run, topic: done_later, status: "failed", failure_kind: "refused", created_at: 2.days.ago)
      create(:triage_run, topic: done_later, phase: "requeue", created_at: 1.day.ago)
      create(:triage_run, topic: claimed_later, status: "failed", created_at: 2.days.ago)
      create(:triage_run, topic: claimed_later, status: "claimed", claimed_at: Time.current, phase: "requeue")
      create(:triage_run, topic: failed_later, created_at: 2.days.ago)
      create(:triage_run, topic: failed_later, status: "failed", phase: "requeue", created_at: 1.day.ago)
      expect(described_class.requeue_failed!).to eq(3)
      expect(TriageRequest.open.pluck(:topic_id)).to eq([ failed_later.id ])
    end

    it "deletes the failed runs of a merged topic without queueing it" do
      target = create(:topic)
      merged = create(:topic, merged_into_topic_id: target.id)
      create(:triage_run, topic: merged, status: "failed", failure_kind: "refused")
      expect { expect(described_class.requeue_failed!).to eq(1) }.not_to raise_error
      expect(TriageRequest.count).to eq(0)
    end

    it "does not raise next to a separate open request" do
      topic = create(:topic)
      run = create(:triage_run, topic:, status: "timeout", phase: "requeue")
      create(:triage_request, topic:, triage_run: run)
      create(:triage_request, topic:)
      expect { described_class.requeue_failed! }.not_to raise_error
      expect(TriageRequest.open.where(topic_id: topic.id).count).to eq(1)
    end

    it "clears run references of links and holds" do
      topic, other = create_list(:topic, 2)
      run = create(:triage_run, topic:, status: "failed")
      TriageLink.upsert_pair!(topic.id, other.id, evidence: "judged", source: "agent", run:)
      create(:triage_hold, topic:, triage_run: run)
      described_class.requeue_failed!
      expect(TriageLink.first.triage_run_id).to be_nil
      expect(TriageHold.first.triage_run_id).to be_nil
    end
  end
end
