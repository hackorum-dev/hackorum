require "rails_helper"

RSpec.describe Lineage::OtherThreadRelabel do
  let(:commit) { create(:commit) }
  let(:here) { create(:topic) }
  let(:there) { create(:topic) }
  let(:explained) do
    "The patch belongs to [topic:#{there.id}]. This is the other_thread case, represented as " \
      "not_this_thread because the output schema lacks other_thread."
  end

  def judged(evidence:, other_threads:, topic: here, raw: nil)
    candidate = { "sha" => commit.sha, "backports" => [] }
    candidate["other_threads"] = other_threads if other_threads
    entry = { "sha" => commit.sha, "verdict" => "not_this_thread", "evidence" => evidence }
    run = create(:patchset_run, topic: topic, bundle_index: { "candidates" => [ candidate ] },
                                raw_result: raw || { "verdicts" => [ entry ] })
    create(:commit_verdict, patchset_run: run, commit: commit, verdict: "not_this_thread", confidence: 0.9,
                            evidence: evidence)
  end

  def committed_there = [ { "topic_id" => there.id, "verdict" => "as_is", "source_message_id" => 1 } ]

  it "relabels a verdict citing the thread the commit came from and cleans its evidence" do
    v = judged(evidence: explained, other_threads: committed_there)
    expect(described_class.new.plan).to include(relabel: 1, recheck: 0, evidence_cleaned: 1)
    expect(described_class.new.apply!).to eq(relabeled: 1, rechecks: 0)

    v.reload
    expect(v.verdict).to eq("other_thread")
    expect(v.evidence).to eq("The patch belongs to [topic:#{there.id}].")
    entry = v.patchset_run.reload.raw_result["verdicts"].first
    expect(entry).to include("verdict" => "other_thread", "evidence" => v.evidence)
  end

  it "relabels the merged and the own answer of an update run" do
    entry = { "sha" => commit.sha, "verdict" => "not_this_thread", "evidence" => explained }
    v = judged(evidence: explained, other_threads: committed_there,
               raw: { "verdicts" => [ entry ], "update" => { "verdicts" => [ entry.dup ] } })
    described_class.new.apply!
    raw = v.patchset_run.reload.raw_result
    expect([ raw["verdicts"].first["verdict"], raw["update"]["verdicts"].first["verdict"] ]).to eq(%w[other_thread other_thread])
  end

  it "relabels a verdict that says so when the other thread is not judged yet" do
    v = judged(evidence: "Implemented in the linked thread; not_this_thread stands in because the schema lacks other_thread.",
               other_threads: [ { "topic_id" => there.id, "verdict" => nil, "source_message_id" => nil } ])
    described_class.new.apply!
    expect(v.reload).to have_attributes(verdict: "other_thread", evidence: "Implemented in the linked thread.")
  end

  it "opens a recheck when the evidence gives no sign, once" do
    v = judged(evidence: "No patchset here matches.",
               other_threads: [ { "topic_id" => there.id, "verdict" => nil, "source_message_id" => nil } ])
    expect(described_class.new.apply!).to eq(relabeled: 0, rechecks: 1)
    expect(LineageRecheck.open.pluck(:topic_id, :commit_id)).to eq([ [ here.id, commit.id ] ])
    expect(described_class.new.apply!).to eq(relabeled: 0, rechecks: 0)
    expect(v.reload.verdict).to eq("not_this_thread")
  end

  it "leaves verdicts without other threads, and superseded runs" do
    judged(evidence: explained, other_threads: nil)
    old = judged(evidence: explained, other_threads: committed_there, topic: there)
    create(:patchset_run, topic: there)
    expect(described_class.new.plan).to include(relabel: 0, recheck: 0)
    expect(old.reload.verdict).to eq("not_this_thread")
  end

  it "logs what it changed" do
    v = judged(evidence: explained, other_threads: committed_there)
    log = StringIO.new
    described_class.new.apply!(log: log)
    line = JSON.parse(log.string.lines.first)
    expect(line["run_id"]).to eq(v.patchset_run_id)
    expect(line["verdicts"]).to eq([ { "id" => v.id, "sha" => commit.sha, "evidence_was" => explained } ])
    expect(line["raw_result_was"]["verdicts"].first["verdict"]).to eq("not_this_thread")
  end

  describe ".clean" do
    def clean(text) = described_class.clean(text)

    it "drops a parenthetical" do
      expect(clean("It came from [topic:9] (represented as not_this_thread because the output schema lacks other_thread)."))
        .to eq("It came from [topic:9].")
    end

    it "drops the clause after a semicolon or but" do
      expect(clean("Only the report is here; not_this_thread represents the other_thread case. Tests in [msg:1]."))
        .to eq("Only the report is here. Tests in [msg:1].")
      expect(clean("The decision is here, as [msg:2] confirms, but provenance is encoded as not_this_thread because other_thread is unavailable."))
        .to eq("The decision is here, as [msg:2] confirms.")
    end

    it "drops a whole explaining sentence" do
      expect(clean("Matches [msg:3]. The output schema lacks other_thread, so not_this_thread represents that attribution."))
        .to eq("Matches [msg:3].")
      expect(clean("Matches [msg:3]. not_this_thread represents other_thread because the output schema lacks that value."))
        .to eq("Matches [msg:3].")
    end

    it "keeps the clauses after the explanation" do
      expect(clean("Other-thread attribution, represented as not_this_thread because the output schema lacks other_thread: " \
                   "[topic:9] matches [msg:4]."))
        .to eq("[topic:9] matches [msg:4].")
      expect(clean("Provenance is external, represented as not_this_thread because the output schema lacks other_thread; " \
                   "the trailer links [msg:5]."))
        .to eq("The trailer links [msg:5].")
      expect(clean("The schema lacks other_thread, so not_this_thread stands in: [commit:abc] adds a guard, while the link stays valid."))
        .to eq("[commit:abc] adds a guard, while the link stays valid.")
      expect(clean("This supersedes [msg:6] and is represented as not_this_thread because the output schema lacks other_thread."))
        .to eq("This supersedes [msg:6].")
      expect(clean("[msg:7] requests the backport, making this other-thread attribution expressed using the available schema verdict."))
        .to eq("[msg:7] requests the backport.")
    end

    it "keeps database schemas" do
      text = "It moves the view to information_schema. The pg_catalog schema keeps the old name."
      expect(clean(text)).to eq(text)
    end

    it "keeps the text when nothing would be left" do
      text = "not_this_thread stands in for other_thread."
      expect(clean(text)).to eq(text)
    end
  end
end
