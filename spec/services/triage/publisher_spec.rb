require "rails_helper"

RSpec.describe Triage::Publisher do
  before { Triage::Setup.call! }

  it "writes the note with tags and summary for the current public run" do
    run = create(:triage_run, verdict: "confirmed_bug", repro_status: "reproduced", impact: "medium", has_test: true,
                              result: triage_result("summary" => "Fails on 16+."))
    described_class.call(run)
    expect(Triage::BotNote.new(run.topic).note.body).to eq("@global #reproduced #confirmed-bug #impact-medium #has-test\nFails on 16+.")
  end

  it "lists the findings of a multi-report thread" do
    run = create(:triage_run, verdict: "multi_report", result: triage_result("verdict" => "multi_report", "repro" => nil, "impact" => nil, "test" => nil,
                                                                             "findings" => [ "A crashes", "B is slow" ], "summary" => "A list of 2 reports."))
    described_class.call(run)
    expect(Triage::BotNote.new(run.topic).note.body).to end_with("A list of 2 reports.\n- A crashes\n- B is slow")
  end

  it "does nothing for a held run, an older run, or a failed run" do
    held = create(:triage_run, held: "security", verdict: "confirmed_bug", result: triage_result)
    failed = create(:triage_run, status: "failed")
    old = create(:triage_run, verdict: "needs_info", repro_status: "unclear", created_at: 2.days.ago, result: triage_result("summary" => "old"))
    create(:triage_run, topic: old.topic, held: "security", verdict: "confirmed_bug", result: triage_result)
    [ held, failed, old ].each { |run| described_class.call(run) }
    expect(Note.where(author_id: Triage.bot_user.id).count).to eq(0)
    expect(CommitTopic.count).to eq(0)
  end

  it "links a bisect-confirmed fix and its master original, not an agent-read one" do
    master = create(:commit, sha: "1" * 40)
    backpatch = create(:commit, sha: "2" * 40, cherry_picked_from_sha: master.sha)
    read_only = create(:commit, sha: "3" * 40)
    run = create(:triage_run, verdict: "already_fixed", repro_status: "reproduced", result: triage_result("verdict" => "already_fixed", "impact" => nil))
    create(:triage_commit, triage_run: run, topic: run.topic, sha: backpatch.sha, commit: backpatch, found_by: "bisect")
    create(:triage_commit, triage_run: run, topic: run.topic, sha: read_only.sha, commit: read_only, found_by: "agent")
    described_class.call(run)
    expect(CommitTopic.where(topic: run.topic).pluck(:commit_id, :source)).to match_array([ [ backpatch.id, "triage" ], [ master.id, "triage" ] ])
    expect(run.topic.reload.commit_count).to eq(2)
    expect { described_class.call(run) }.not_to change(CommitTopic, :count)
  end

  it "keeps an existing trailer link as it is" do
    commit = create(:commit, sha: "4" * 40)
    run = create(:triage_run, verdict: "already_fixed", result: triage_result("verdict" => "already_fixed", "impact" => nil))
    create(:commit_topic, commit:, topic: run.topic, source: "trailer")
    create(:triage_commit, triage_run: run, topic: run.topic, sha: commit.sha, commit:, found_by: "bisect")
    described_class.call(run)
    expect(CommitTopic.where(topic: run.topic).pluck(:source)).to eq(%w[trailer])
  end

  it "upgrades an llm link to triage and leaves a triage link as it is" do
    llm = create(:commit, sha: "7" * 40)
    kept = create(:commit, sha: "8" * 40)
    run = create(:triage_run, verdict: "already_fixed", result: triage_result("verdict" => "already_fixed", "impact" => nil))
    create(:commit_topic, commit: llm, topic: run.topic, source: "llm", confidence: 0.8)
    create(:commit_topic, commit: kept, topic: run.topic, source: "triage", confidence: 1.0)
    [ llm, kept ].each { |c| create(:triage_commit, triage_run: run, topic: run.topic, sha: c.sha, commit: c, found_by: "bisect") }
    described_class.call(run)
    expect(CommitTopic.where(topic: run.topic).pluck(:commit_id, :source, :confidence)).to match_array([ [ llm.id, "triage", 1.0 ], [ kept.id, "triage", 1.0 ] ])
  end

  it "links no commit that is unknown or not a fix" do
    commit = create(:commit, sha: "5" * 40)
    run = create(:triage_run, verdict: "already_fixed", result: triage_result("verdict" => "already_fixed", "impact" => nil))
    create(:triage_commit, triage_run: run, topic: run.topic, sha: "6" * 40, commit_id: nil, found_by: "bisect")
    create(:triage_commit, triage_run: run, topic: run.topic, role: "introduced", sha: commit.sha, commit:, found_by: "bisect")
    described_class.call(run)
    expect(CommitTopic.count).to eq(0)
  end

  it "does not fail on a note an admin took over" do
    run = create(:triage_run, verdict: "needs_info", repro_status: "unclear", result: triage_result("verdict" => "needs_info", "impact" => nil))
    described_class.call(run)
    note = Triage::BotNote.new(run.topic).note
    note.update_columns(last_editor_id: create(:user).id)
    run2 = create(:triage_run, topic: run.topic, verdict: "needs_info", repro_status: "unclear", result: triage_result("verdict" => "needs_info", "impact" => nil, "summary" => "new"))
    expect { described_class.call(run2) }.not_to raise_error
    expect(note.reload.body).not_to include("new")
  end
end
