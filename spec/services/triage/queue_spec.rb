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

  it "respects an admin's correction of the classification note" do
    topic = bug_thread
    note = Classify::BotNote.new(topic).note
    NoteBuilder.new(author: create(:user, admin: true)).update!(note:, body: "@global #bug #not-a-bug")
    expect(described_class.phase_scope("first")).not_to include(topic)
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

  it "records who requested" do
    user = create(:user)
    request = described_class.requeue!(bug_thread, by: user)
    expect(request.requested_by).to eq(user)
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

  it "rejects an unknown phase" do
    expect { described_class.phase_scope("other") }.to raise_error(ArgumentError)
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

    it "brings back the first phase of a topic" do
      topic = bug_thread
      create(:triage_run, topic:, status: "failed", phase: "first")
      described_class.requeue_failed!
      expect(TriageRequest.count).to eq(0)
      expect(described_class.next).to eq([ topic, "first" ])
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
