require "rails_helper"

RSpec.describe Triage::Claims do
  let(:now) { Time.zone.parse("2026-12-01 12:00") }

  before do
    Triage::Setup.call!
    travel_to(now)
  end

  after { travel_back }

  around do |ex|
    Dir.mktmpdir { |dir| with_env("TRIAGE_BUNDLES_ROOT" => dir) { ex.run } }
  end

  def upload(fields = { exit_code: 0 }, result: triage_result, files: true)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "result.json")
      File.write(path, JSON.dump(result))
      described_class.result!(@run, fields, result_path: path, files: files ? triage_files(dir) : {})
    end
  end

  def no_upload_rows
    expect([ TriageFile.count, TriageCheck.count, TriageLink.count, TriageCommit.count ]).to eq([ 0, 0, 0, 0 ])
  end

  it "claims the next thread and nothing twice" do
    topic = bug_thread
    run = described_class.claim(worker: "w")
    expect(run).to have_attributes(topic_id: topic.id, status: "claimed", phase: "first", worker: "w",
                                   prompt_version: Triage::BundleWriter.prompt_version, message_count: topic.message_count)
    expect(described_class.claim(worker: "w")).to be_nil
  end

  it "refuses before setup" do
    bug_thread
    Triage.bot_user.update_column(:username, "someone")
    expect { described_class.claim(worker: "w") }.to raise_error(described_class::NotReady)
  end

  it "ties a requeue claim to its request and frees it on release" do
    topic = bug_thread
    create(:triage_run, topic:, status: "done")
    request = Triage::Queue.requeue!(topic)
    run = described_class.claim(worker: "w")
    expect(run.phase).to eq("requeue")
    expect(request.reload.triage_run_id).to eq(run.id)
    described_class.release!(run)
    expect(request.reload.triage_run_id).to be_nil
    expect(described_class.claim(worker: "w").phase).to eq("requeue")
  end

  it "builds the bundle, with the previous run on a requeue" do
    topic = bug_thread
    create(:triage_run, topic:, status: "done", result: triage_result)
    Triage::Queue.requeue!(topic)
    run = described_class.claim(worker: "w")
    tar = described_class.bundle_tar(run)
    names = `tar -tzf #{tar}`.lines.map(&:strip)
    expect(names).to include("./README.md", "./topic.json", "./previous/result.json")
    expect(run.reload.through_message_id).to eq(topic.last_message_id)
  end

  it "builds a first bundle without previous" do
    bug_thread
    run = described_class.claim(worker: "w")
    names = `tar -tzf #{described_class.bundle_tar(run)}`.lines.map(&:strip)
    expect(names).to include("./README.md")
    expect(names).not_to include("./previous/result.json")
  end

  it "fails the run and conflicts when the bundle build breaks" do
    bug_thread
    run = described_class.claim(worker: "w")
    allow_any_instance_of(Triage::BundleWriter).to receive(:write).and_raise("disk full")
    expect { described_class.bundle_tar(run) }.to raise_error(described_class::Conflict, /disk full/)
    expect(run.reload).to have_attributes(status: "failed", failure_kind: "bundle")
    expect(run.error).to include("RuntimeError: disk full")
    expect { described_class.bundle_tar(run) }.to raise_error(described_class::Conflict)
  end

  it "keeps a claim alive by heartbeat and loses it without" do
    bug_thread
    run = described_class.claim(worker: "w")
    travel 50.minutes
    described_class.heartbeat!(run)
    travel 50.minutes
    expect(described_class.claim(worker: "w")).to be_nil
    travel 61.minutes
    expect(described_class.claim(worker: "w2")).to have_attributes(worker: "w2")
    expect { described_class.heartbeat!(run.reload) }.to raise_error(ActiveRecord::RecordNotFound)
  end

  it "refuses a heartbeat on a finished run" do
    bug_thread
    run = described_class.claim(worker: "w")
    described_class.result!(run, { timed_out: true })
    expect { described_class.heartbeat!(run) }.to raise_error(described_class::Conflict)
  end

  it "ingests a result with its files" do
    bug_thread
    @run = described_class.claim(worker: "w")
    upload({ exit_code: 0, model: "claude-opus-5-5-high", input_tokens: 10, failure_kind: "x", duration_s: 12.5 })
    expect(@run.reload).to have_attributes(status: "done", held: "dry", model: "claude-opus-5-5-high",
                                           input_tokens: 10, failure_kind: nil, duration_s: 12.5)
    expect(@run.files.count).to eq(3)
  end

  it "publishes a valid upload when publishing is on" do
    topic = bug_thread
    @run = described_class.claim(worker: "w")
    with_env("TRIAGE_PUBLISH" => "1") { upload }
    expect(@run.reload).to have_attributes(status: "done", held: nil)
    expect(topic.notes.where(author: Triage.bot_user)).to exist
  end

  it "fails the run on a bad result and leaves no partial rows" do
    bug_thread
    @run = described_class.claim(worker: "w")
    upload({ exit_code: 0, model: "m", input_tokens: 7 }, result: triage_result("impact" => nil))
    expect(@run.reload).to have_attributes(status: "failed", failure_kind: "schema", model: "m", input_tokens: 7)
    no_upload_rows
    expect(Triage::Queue.next).to be_nil
  end

  it "marks unexpected ingest errors, keeps the stored fields and leaves nothing behind" do
    topic = bug_thread
    @run = described_class.claim(worker: "w")
    allow(Triage::Publisher).to receive(:call).and_raise("x")
    upload({ exit_code: 0, model: "m", output_tokens: 3 })
    expect(@run.reload).to have_attributes(status: "failed", failure_kind: "ingest", model: "m", output_tokens: 3)
    expect(@run.error).to eq("RuntimeError: x")
    no_upload_rows
    expect(topic.notes.where(author: Triage.bot_user)).to be_empty
  end

  it "keeps the cause of a database error during the ingest" do
    bug_thread
    @run = described_class.claim(worker: "w")
    allow(Triage::Publisher).to receive(:call) { ActiveRecord::Base.connection.execute("SELECT 1 FROM no_such_table") }
    upload({ exit_code: 0, model: "m", input_tokens: 5, output_tokens: 3 })
    expect(@run.reload).to have_attributes(status: "failed", failure_kind: "ingest", model: "m", input_tokens: 5, output_tokens: 3)
    expect(@run.error).to start_with("storing failed: ").and include("no_such_table")
    expect(@run.error).not_to include("InFailedSqlTransaction")
    no_upload_rows
  end

  it "marks errors raised by the ingestor itself" do
    bug_thread
    @run = described_class.claim(worker: "w")
    allow_any_instance_of(Triage::Ingestor).to receive(:call).and_raise("y")
    upload({ exit_code: 0, effort: "high" })
    expect(@run.reload).to have_attributes(status: "failed", failure_kind: "ingest", effort: "high")
  end

  it "stores the processor's failure kind, a timeout, and a missing result" do
    3.times { bug_thread }
    a = described_class.claim(worker: "w")
    described_class.result!(a, { exit_code: 1, failure_kind: "verify", model: "m", error_message: "17/debug declared fail", stderr_tail: "tail" })
    expect(a.reload).to have_attributes(status: "failed", failure_kind: "verify", model: "m")
    expect(a.error).to eq("agent exit 1: 17/debug declared fail\ntail")
    b = described_class.claim(worker: "w")
    described_class.result!(b, { timed_out: true, model: "m", input_tokens: 4 })
    expect(b.reload).to have_attributes(status: "timeout", model: "m", input_tokens: 4)
    c = described_class.claim(worker: "w")
    described_class.result!(c, { exit_code: 0, model: "m" })
    expect(c.reload).to have_attributes(status: "failed", failure_kind: "upload", model: "m")
  end

  it "fails a result whose property name holds a NUL byte" do
    bug_thread
    @run = described_class.claim(worker: "w")
    body = JSON.dump(triage_result).sub("{", "{\"a\\u0000b\": 1, ")
    Dir.mktmpdir do |dir|
      path = File.join(dir, "result.json")
      File.write(path, body)
      expect { described_class.result!(@run, { exit_code: 0 }, result_path: path, files: triage_files(dir)) }.not_to raise_error
    end
    expect(@run.reload).to have_attributes(status: "failed", failure_kind: "schema")
    expect(@run.error).not_to include("\u0000")
    no_upload_rows
  end

  it "fails a run whose error text holds NUL and invalid UTF-8, and cuts long text" do
    2.times { bug_thread }
    a = described_class.claim(worker: "w")
    tail = "a\u0000b \xff\xfe c".dup.force_encoding(Encoding::BINARY)
    described_class.result!(a, { exit_code: 1, stderr_tail: tail, model: "m\u0000#{'x' * 200}", failure_kind: "k" * 100 })
    expect(a.reload).to have_attributes(status: "failed", failure_kind: "k" * 40)
    expect(a.error).to eq("agent exit 1\nab �� c")
    expect(a.model).to eq("m" + "x" * 99)
    b = described_class.claim(worker: "w")
    described_class.result!(b, { exit_code: 1, error_message: "e" * 100_000 })
    expect(b.reload.error.size).to eq(4000)
  end

  it "defaults the failure kind of a failed exit" do
    bug_thread
    run = described_class.claim(worker: "w")
    described_class.result!(run, { exit_code: 2 })
    expect(run.reload).to have_attributes(status: "failed", failure_kind: "agent", error: "agent exit 2")
  end

  it "does not offer a failed thread again" do
    bug_thread
    run = described_class.claim(worker: "w")
    described_class.result!(run, { exit_code: 1 })
    expect(described_class.claim(worker: "w")).to be_nil
  end

  it "refuses a second result" do
    bug_thread
    @run = described_class.claim(worker: "w")
    upload
    expect { upload }.to raise_error(described_class::Conflict)
  end

  it "drops the run of a thread that was merged away" do
    topic = bug_thread
    run = described_class.claim(worker: "w")
    topic.update!(merged_into_topic_id: bug_thread.id)
    expect { described_class.result!(run, { exit_code: 0 }) }.to raise_error(described_class::Conflict)
    expect(TriageRun.exists?(run.id)).to be(false)
  end

  it "releases a claim and removes its bundle" do
    bug_thread
    run = described_class.claim(worker: "w")
    tar = described_class.bundle_tar(run)
    expect(tar).to exist
    described_class.release!(run)
    expect(TriageRun.exists?(run.id)).to be(false)
    expect(tar).not_to exist
  end
end
