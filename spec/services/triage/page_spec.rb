require "rails_helper"

RSpec.describe Triage::Page do
  let(:topic) { create(:topic) }
  let(:admin) { create(:user, admin: true) }
  let(:member) { create(:user) }

  def page_for(run, user = member, for_topic = topic)
    described_class.new(for_topic, run, Triage::Visibility.new(for_topic, user))
  end

  def run_on(t = topic, age: 0, **attrs)
    create(:triage_run, topic: t, created_at: age.days.ago, **attrs)
  end

  def file_of(run, name, body = "x")
    create(:triage_file, triage_run: run, name:, body:, kind: Triage::Ingestor::KINDS.fetch(name, "log"))
  end

  let(:multi_report) do
    run_on(verdict: "multi_report", result: {
      "verdict" => "multi_report", "repro" => nil, "test" => nil,
      "fix" => { "status" => "none_found", "commits" => [], "evidence" => "" },
      "introduced_by" => nil, "affected_versions" => [], "impact" => nil,
      "hardening" => { "is" => false, "reason" => "" }, "regression" => false,
      "security" => { "is_security" => false }, "related" => [], "same_as" => [],
      "findings" => [], "summary" => "many bugs"
    })
  end

  describe "a multi-report without optional parts" do
    it "returns nils and empty lists" do
      page = page_for(multi_report)

      expect(page.matrix).to be_nil
      expect(page.checked).to be_nil
      expect(page.commits).to eq([])
      expect(page.files).to eq([])
      expect(page.files_note).to be_nil
      expect(page.links).to eq([])
      expect(page.related).to eq([])
      expect(page.custom_builds).to be_nil
      expect(page.earlier_runs).to eq([])
      expect(page.prose).to include(repro_how: nil, effect: nil, hardening_reason: nil, summary: "many bugs", findings: [])
    end

    it "survives a run without a result" do
      page = page_for(run_on(result: nil))

      expect(page.prose.values.compact).to eq([ [] ])
      expect(page.related).to eq([])
    end
  end

  describe "#header" do
    it "carries the run facts and tags" do
      run = run_on(model: "m", effort: "high", verdict: "confirmed_bug", repro_status: "reproduced")

      expect(page_for(run).header).to include(model: "m", effort: "high", run_id: run.id, tags: Triage::Ingestor.tags_for(run))
    end
  end

  describe "#matrix" do
    it "orders versions numerically with master last and flavors debug, release, others" do
      run = run_on
      other = run_on(age: 5)
      %w[master 16 15 9.6 REL_X].each do |v|
        %w[zz release debug].each { |f| create(:triage_check, triage_run: run, version: v, flavor: f) }
      end
      create(:triage_check, triage_run: other, version: "99")

      matrix = page_for(run).matrix

      expect(matrix[:versions]).to eq(%w[9.6 15 16 REL_X master])
      expect(matrix[:flavors]).to eq(%w[debug release zz])
      expect(matrix[:cells][[ "15", "debug" ]]).to be_a(TriageCheck)
      expect(matrix[:cells][[ "15", "debug" ]].triage_run_id).to eq(run.id)
      expect(matrix[:cells].keys.map(&:first)).not_to include("99")
    end

    it "is nil without checks" do
      expect(page_for(run_on).matrix).to be_nil
    end
  end

  describe "#checked" do
    it "gives the latest check time and the master sha" do
      run = run_on
      create(:triage_check, triage_run: run, version: "16", checked_at: 2.days.ago)
      create(:triage_check, triage_run: run, version: "master", sha: "a" * 40, checked_at: 1.day.ago)

      checked = page_for(run).checked

      expect(checked[:at]).to be_within(1.second).of(1.day.ago)
      expect(checked[:master_sha]).to eq("a" * 40)
    end
  end

  describe "#commits" do
    it "lists fixes first, with the commit row when known" do
      run = run_on
      known = create(:commit)
      create(:triage_commit, triage_run: run, role: "introduced", sha: "b" * 40, version: "14")
      create(:triage_commit, triage_run: run, role: "fix", sha: "c" * 40, commit: known, found_by: "bisect")
      create(:triage_commit, triage_run: run, role: "fix", sha: "d" * 40)

      list = page_for(run).commits

      expect(list.map { |c| c[:role] }).to eq(%w[fix fix introduced])
      expect(list.first).to include(sha: "c" * 40, found_by: "bisect", commit: known)
      expect(list[1][:commit]).to be_nil
    end
  end

  describe "#files" do
    it "lists the visible files of the run" do
      run = run_on
      file_of(run, "test.patch")
      file_of(run, "matrix.json")
      file_of(run, "logs/proxy.txt")

      expect(page_for(run).files.map { |e| e[:file].name }).to eq(%w[test.patch])
      expect(page_for(run, admin).files.map { |e| e[:file].name }).to match_array(%w[test.patch matrix.json logs/proxy.txt])
    end

    it "does not load the bodies" do
      run = run_on
      file_of(run, "test.patch")

      expect(page_for(run).files.first[:file].has_attribute?(:body)).to be(false)
    end

    it "takes the test files of the owner run for a reused test" do
      owner = create(:topic)
      owner_run = run_on(owner)
      file_of(owner_run, "test.patch")
      file_of(owner_run, "matrix.json")
      run = run_on(test_topic_id: owner.id)
      file_of(run, "custom_builds.json")

      page = page_for(run)

      expect(page.files.map { |e| [ e[:file].name, e[:owner_topic] ] }).to match_array([ [ "custom_builds.json", topic ], [ "test.patch", owner ] ])
      expect(page.files_note).to be_nil
    end

    it "withholds the files of a held thread and says so" do
      run = run_on
      file_of(run, "test.patch")
      create(:triage_hold, topic:, reason: "security")

      expect(page_for(run).files).to eq([])
      expect(page_for(run).files_note).to eq("Files are not available at the moment.")
      expect(page_for(run, admin).files_note).to eq("Files withheld: the thread has an active hold.")
      expect(page_for(run, admin).files.size).to eq(1)
    end

    it "withholds a reused test while its owner is held" do
      owner = create(:topic)
      file_of(run_on(owner), "test.patch")
      run = run_on(test_topic_id: owner.id)
      create(:triage_hold, topic: owner, reason: "security")

      page = page_for(run)

      expect(page.files).to eq([])
      expect(page.files_note).to eq("Files are not available at the moment.")
      expect(page_for(run, admin).files_note).to eq("Test withheld: the test's thread has an active hold or its run is not public.")
    end

    it "does not say test withheld for a run without a test" do
      run = run_on
      create(:triage_hold, topic: create(:topic), reason: "security")

      expect(page_for(run).files_note).to be_nil
    end
  end

  describe "#links" do
    it "lists visible links, strongest evidence first" do
      a, b, c = create_list(:topic, 3)
      [ a, b, c ].each { |t| run_on(t) }
      create(:triage_link, pair: [ topic.id, a.id ].sort, evidence: "judged")
      create(:triage_link, pair: [ topic.id, b.id ].sort, evidence: "same_fix", source: "server")
      create(:triage_link, pair: [ topic.id, c.id ].sort, evidence: "same_test")
      create(:triage_hold, topic: c, reason: "security")
      create(:triage_link, pair: [ a.id, b.id ].sort)

      links = page_for(run_on).links

      expect(links.map { |l| [ l[:topic], l[:evidence], l[:source] ] }).to eq([ [ b, "same_fix", "server" ], [ a, "judged", "agent" ] ])
      expect(page_for(run_on, admin).links.map { |l| l[:topic] }).to eq([ b, c, a ])
    end

    it "costs the same queries for one link or several" do
      run = run_on
      others = create_list(:topic, 3).each { |t| run_on(t) }
      unpublished = create(:topic).tap { |t| run_on(t, held: "dry") }
      create(:triage_link, pair: [ topic.id, others[0].id ].sort, triage_run: run)
      one = captured_queries { page_for(run, nil).links }.size

      others.drop(1).each { |t| create(:triage_link, pair: [ topic.id, t.id ].sort, triage_run: run) }
      create(:triage_link, pair: [ topic.id, unpublished.id ].sort, triage_run: run)
      links = nil
      several = captured_queries { links = page_for(run, nil).links }.size

      expect(links.map { |l| l[:topic] }).to match_array(others)
      expect(several).to eq(one)
    end
  end

  describe "#related" do
    it "keeps visible, known topics" do
      shown = create(:topic)
      held = create(:topic)
      create(:triage_hold, topic: held, reason: "security")
      run = run_on(result: { "related" => [
        { "topic_id" => shown.id, "relation" => "duplicate", "evidence" => "same text" },
        { "topic_id" => held.id, "relation" => "same_area", "evidence" => "e" },
        { "topic_id" => 0, "relation" => "has_fix", "evidence" => "e" }
      ] })

      expect(page_for(run).related).to eq([ { topic: shown, relation: "duplicate", evidence: "same text" } ])
      expect(page_for(run, admin).related.map { |r| r[:topic] }).to eq([ shown, held ])
    end
  end

  describe "#custom_builds" do
    it "parses valid json and ignores garbage" do
      run = run_on
      file_of(run, "custom_builds.json", '[{"name":"b"}]')
      expect(page_for(run).custom_builds).to eq([ { "name" => "b" } ])

      bad = run_on
      file_of(bad, "custom_builds.json", "{nope")
      expect(page_for(bad).custom_builds).to be_nil
    end
  end

  describe "odd results" do
    it "tolerates non-hash intermediate values and non-hash builds" do
      run = run_on(result: { "repro" => "x", "impact" => [ 1 ], "fix" => 3, "summary" => "s" })
      file_of(run, "custom_builds.json", '[{"a":1}, 2, "x"]')
      page = page_for(run)

      expect(page.prose).to include(repro_how: nil, effect: nil, fix_evidence: nil, summary: "s")
      expect(page.custom_builds).to eq([ { "a" => 1 } ])
    end
  end

  describe "#earlier_runs" do
    it "gives other published runs to members and every other run to admins" do
      old = run_on(age: 3)
      held = run_on(age: 2, held: "security")
      failed = run_on(age: 1, status: "failed")
      current = run_on
      run_on(create(:topic))

      expect(page_for(current).earlier_runs).to eq([ old ])
      expect(page_for(current, admin).earlier_runs).to eq([ failed, held, old ])
    end

    it "does not load the results" do
      run_on(age: 1)

      expect(page_for(run_on).earlier_runs.sole.has_attribute?(:result)).to be(false)
    end
  end

  describe "#prose" do
    it "reads the display texts of the result" do
      run = run_on(result: {
        "repro" => { "how" => "h", "reason" => "r" },
        "impact" => { "effect" => "crash", "reach" => "ordinary", "production_effect" => "p", "rationale" => "ra" },
        "hardening" => { "is" => true, "reason" => "hr" },
        "fix" => { "evidence" => "fe" }, "introduced_by" => { "evidence" => "ie" },
        "findings" => [ "<b>x</b>" ], "summary" => "s"
      })

      expect(page_for(run).prose).to eq(
        repro_how: "h", repro_reason: "r", effect: "crash", reach: "ordinary", production_effect: "p", rationale: "ra",
        hardening_reason: "hr", fix_evidence: "fe", introduced_evidence: "ie", summary: "s", findings: [ "<b>x</b>" ]
      )
    end
  end
end
