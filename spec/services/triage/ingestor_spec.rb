require "rails_helper"

RSpec.describe Triage::Ingestor do
  before { Triage::Setup.call! }
  let(:topic) { create(:topic) }
  let(:run) { create(:triage_run, topic:, status: "claimed") }

  around { |ex| Dir.mktmpdir { |d| @dir = d; ex.run } }

  def ingest(result = triage_result, files = triage_files(@dir))
    path = File.join(@dir, "result.json")
    File.write(path, result.is_a?(String) ? result : JSON.dump(result))
    described_class.new(run).call(path, files:)
  end

  def points(commit, parent_outcome: "fail", commit_outcome: "pass", proven: true)
    { "version" => "17", "flavor" => "debug", "commit" => commit, "parent" => "c" * 40, "commit_outcome" => commit_outcome,
      "parent_outcome" => parent_outcome, "signature" => nil, "proven" => proven }
  end

  def bisect(find, first, **over)
    { "find" => find, "first" => first, "version" => "17", "flavor" => "debug", "old" => "1" * 40, "new" => "2" * 40,
      "reason" => nil, "steps" => first ? [ { "sha" => first, "outcome" => "pass" } ] : [] }.merge(over.transform_keys(&:to_s))
  end

  def fixed_by(sha, **over)
    triage_result("verdict" => "already_fixed", "impact" => nil,
                  "fix" => { "status" => "found", "commits" => [ { "sha" => sha, "version" => "master" } ], "evidence" => "e" }, **over)
  end

  it "stores the run, the files, the checks and the commits" do
    sha = "a" * 40
    commit = create(:commit, sha:)
    files = triage_files(@dir, matrix: triage_matrix("15/debug" => "pass", "17/debug" => "fail", "17/release" => "fail"))
    ingest(triage_result("fix" => { "status" => "found", "commits" => [ { "sha" => sha[0, 12], "version" => "master" } ], "evidence" => "e" },
                         "regression" => true), files)
    expect(run.reload).to have_attributes(status: "done", verdict: "confirmed_bug", repro_status: "reproduced",
                                          impact: "high", regression: true, has_test: true, test_topic_id: nil)
    expect(run.files.pluck(:name, :kind)).to match_array([ %w[test.json manifest], %w[test.patch test_patch], %w[matrix.json matrix] ])
    expect(run.checks.pluck(:version, :flavor, :outcome)).to match_array([ %w[15 debug pass], %w[17 debug fail], %w[17 release fail] ])
    expect(run.checks.find_by(version: "17", flavor: "debug").signature["checks"]).to eq([ "x" ])
    expect(run.commits.sole).to have_attributes(role: "fix", found_by: "agent", commit_id: commit.id)
    expect(described_class.tags_for(run)).to eq(%w[reproduced confirmed-bug impact-high regression has-test])
  end

  it "has no test without a failing cell or a proven fix" do
    ingest(triage_result, triage_files(@dir, matrix: triage_matrix("17/debug" => "pass")))
    expect(run.reload.has_test).to be(false)
    expect(described_class.tags_for(run)).not_to include("has-test")
  end

  it "marks a fix as bisect-confirmed only with a proof file" do
    sha = "b" * 40
    points = { "version" => "17", "flavor" => "debug", "commit" => sha, "parent" => "c" * 40, "commit_outcome" => "pass",
               "parent_outcome" => "fail", "signature" => { "checks" => [ "x" ] }, "proven" => true }
    files = triage_files(@dir, matrix: triage_matrix("17/debug" => "pass"), extra: { "points.json" => JSON.dump(points) })
    ingest(triage_result("verdict" => "already_fixed", "impact" => nil,
                         "fix" => { "status" => "found", "commits" => [ { "sha" => sha, "version" => "17" } ], "evidence" => "e" }), files)
    expect(run.reload.commits.sole.found_by).to eq("bisect")
    expect(run.has_test).to be(true)
    expect(run.checks.where(at_commit: true).pluck(:sha, :outcome)).to match_array([ [ "c" * 40, "fail" ], [ sha, "pass" ] ])
  end

  it "does not confirm a fix through bisect.json alone" do
    sha = "b" * 40
    ingest(fixed_by(sha), triage_files(@dir, extra: { "bisect.json" => JSON.dump(bisect("fix", sha)) }))
    expect(run.reload.commits.sole.found_by).to eq("agent")
  end

  it "rejects points.json whose proven does not match its outcomes" do
    sha = "b" * 40
    [ points(sha, parent_outcome: "pass"), points(sha, commit_outcome: "fail"), points(sha, proven: false),
      points(sha, parent_outcome: "maybe", proven: false) ].each do |p|
      expect { ingest(fixed_by(sha), triage_files(@dir, extra: { "points.json" => JSON.dump(p) })) }
        .to raise_error(described_class::Error, /points.json/), p.inspect
    end
    ingest(fixed_by(sha), triage_files(@dir, extra: { "points.json" => JSON.dump(points(sha, parent_outcome: "pass", proven: false)) }))
    expect(run.reload.commits.sole.found_by).to eq("agent")
  end

  it "rejects an incomplete bisect.json" do
    sha = "e" * 40
    [ bisect("fix", sha).except("old"), bisect("fix", sha).except("steps"), bisect("both", sha), bisect("fix", sha, steps: []),
      bisect("fix", sha, steps: [ { "sha" => sha } ]), bisect("fix", sha, steps: "x"), bisect("fix", sha, version: 17) ].each do |b|
      expect { ingest(triage_result, triage_files(@dir, extra: { "bisect.json" => JSON.dump(b) })) }
        .to raise_error(described_class::Error, /bisect.json/), b.inspect
    end
    ingest(triage_result, triage_files(@dir, extra: { "bisect.json" => JSON.dump(bisect("fix", nil, reason: "too far")) }))
    expect(run.reload.status).to eq("done")
  end

  it "rejects proof files without a test" do
    sha = "b" * 40
    no_test = fixed_by(sha, "test" => nil, "repro" => { "status" => "not_reproduced", "how" => "read", "reason" => "r", "reporter_versions" => [] })
    { "points.json" => points(sha), "bisect.json" => bisect("fix", sha) }.each do |name, body|
      path = File.join(@dir, name)
      File.write(path, JSON.dump(body))
      expect { ingest(no_test, { name => path }) }.to raise_error(described_class::Error, /no test/)
    end
    expect([ TriageCommit.count, CommitTopic.count ]).to eq([ 0, 0 ])
  end

  it "stores the full sha of a commit it resolves, and empty shas as nil" do
    commit = create(:commit, sha: "ab" * 20)
    matrix = triage_matrix("17/debug" => "fail", "15/debug" => "n/a")
    matrix["cells"]["15/debug"]["sha"] = ""
    ingest(triage_result("fix" => { "status" => "found", "commits" => [ { "sha" => commit.sha[0, 12], "version" => "17" } ], "evidence" => "e" }),
           triage_files(@dir, matrix:, extra: { "points.json" => JSON.dump(points(commit.sha[0, 12]).merge("parent" => "")) }))
    expect(run.reload.commits.sole).to have_attributes(sha: commit.sha, commit_id: commit.id, found_by: "bisect")
    expect(run.result.dig("fix", "commits", 0, "sha")).to eq(commit.sha[0, 12])
    expect(run.checks.find_by(version: "15").sha).to be_nil
    expect(run.checks.find_by(at_commit: true, outcome: "fail").sha).to be_nil
  end

  it "checks the test manifest" do
    [ { "module" => "t", "tests" => [] }, { "kind" => "regress", "module" => 1, "tests" => [] }, { "kind" => "regress", "module" => "t", "tests" => "t" },
      { "kind" => "regress", "module" => "t", "tests" => [], "needs" => { "debug_patch" => true } } ].each do |manifest|
      expect { ingest(triage_result, triage_files(@dir, extra: { "test.json" => JSON.dump(manifest) })) }
        .to raise_error(described_class::Error, /test.json/), manifest.inspect
    end
    manifest = { "kind" => "regress", "module" => "t", "tests" => [ "t" ], "needs" => { "debug_patch" => true }, "anything" => [ 1 ] }
    ingest(triage_result, triage_files(@dir, extra: { "test.json" => JSON.dump(manifest), "debug.patch" => "diff\n" }))
    expect(run.reload.files.pluck(:name)).to include("debug.patch")
  end

  it "caps lists, text and matrix cells" do
    many = (1..51).map { |i| { "topic_id" => i, "evidence" => "judged", "reason" => "r" } }
    expect { ingest(triage_result("same_as" => many)) }.to raise_error(described_class::Error, /schema/)
    expect { ingest(triage_result("summary" => "x" * 4001)) }.to raise_error(described_class::Error, /schema/)
    expect { ingest(triage_result("affected_versions" => [ "1" * 41 ])) }.to raise_error(described_class::Error, /schema/)
    cells = (1..201).to_h { |i| [ "#{i}/debug", "pass" ] }
    expect { ingest(triage_result, triage_files(@dir, matrix: triage_matrix(cells))) }.to raise_error(described_class::Error, /200 cells/)
    steps = Array.new(201) { { "sha" => "1" * 40, "outcome" => "fail" } }
    expect { ingest(triage_result, triage_files(@dir, extra: { "bisect.json" => JSON.dump(bisect("fix", "1" * 40, steps:)) })) }
      .to raise_error(described_class::Error, /200 steps/)
    expect(run.reload.status).to eq("claimed")
  end

  it "keeps the database error and a usable outer transaction when storing fails" do
    allow(Triage::Publisher).to receive(:call) { ActiveRecord::Base.connection.execute("SELECT 1 FROM no_such_table") }
    ActiveRecord::Base.transaction(requires_new: true) do
      expect { ingest }.to raise_error(described_class::StorageError, /storing failed: .*no_such_table/)
      expect(run).not_to be_changed
      expect(run.status).to eq("claimed")
      expect(ActiveRecord::Base.connection.select_value("SELECT 1")).to eq(1)
    end
    expect([ TriageFile.count, TriageCheck.count, TriageCommit.count, TriageLink.count, TriageHold.count ]).to eq([ 0, 0, 0, 0, 0 ])
  end

  it "takes a multi-report thread without repro, test or impact" do
    ingest(triage_result("verdict" => "multi_report", "repro" => nil, "impact" => nil, "test" => nil,
                         "findings" => [ "A crashes", "B is slow" ]), {})
    expect(run.reload).to have_attributes(status: "done", verdict: "multi_report", repro_status: nil, has_test: false)
    expect(described_class.tags_for(run)).to eq(%w[multi-report])
  end

  it "rejects what does not hold together, leaving nothing behind" do
    bad = [
      [ triage_result("impact" => nil), triage_files(@dir) ],
      [ triage_result("verdict" => "needs_info"), triage_files(@dir) ],
      [ triage_result("security" => { "is_security" => true, "attacker" => "", "lacks" => "x", "gains" => "y", "reason" => "r" }), triage_files(@dir) ],
      [ triage_result, triage_files(@dir).except("matrix.json") ],
      [ triage_result("test" => nil), triage_files(@dir) ],
      [ triage_result, triage_files(@dir, extra: { "run.sh" => "x" }) ],
      [ triage_result, triage_files(@dir, extra: { "logs/../x.txt" => "x" }) ],
      [ triage_result, triage_files(@dir, extra: { "debug.patch" => "x" * 600_000 }) ],
      [ triage_result("extra" => 1), triage_files(@dir) ]
    ]
    bad.each do |result, files|
      expect { ingest(result, files) }.to raise_error(described_class::Error)
    end
    expect([ TriageFile.count, TriageCheck.count, TriageCommit.count ]).to eq([ 0, 0, 0 ])
    expect(run.reload.status).to eq("claimed")
  end

  def test_owner(topic = create(:topic), **attrs)
    owner = create(:triage_run, topic:, has_test: true, **attrs)
    create(:triage_file, triage_run: owner, name: "test.patch", kind: "test_patch") unless attrs[:test_topic_id]
    owner
  end

  def reuse(id)
    ingest(triage_result("test" => { "reused_from" => id }), triage_files(@dir).slice("matrix.json"))
  end

  it "accepts a reused test only from a thread that has one and is not held" do
    owner = test_owner.topic
    reuse(owner.id)
    expect(run.reload).to have_attributes(test_topic_id: owner.id, has_test: true)
    expect(run.files.pluck(:name)).to eq(%w[matrix.json])
  end

  it "rejects a reused test from a thread without test, a held thread, or itself" do
    no_test = create(:topic).tap { |t| create(:triage_run, topic: t, has_test: false) }
    held = test_owner.topic.tap { |t| create(:triage_hold, topic: t) }
    no_patch = create(:topic).tap { |t| create(:triage_run, topic: t, has_test: true) }
    [ no_test.id, held.id, no_patch.id, topic.id, 0 ].each do |id|
      expect { reuse(id) }.to raise_error(described_class::Error)
    end
  end

  it "checks the owner behind a reusing thread" do
    owner = test_owner(created_at: 2.days.ago).topic
    middle = test_owner(test_topic_id: owner.id).topic
    create(:triage_hold, topic: owner)
    expect { reuse(middle.id) }.to raise_error(described_class::Error, /#{owner.id} is held/)

    TriageHold.delete_all
    middle_held = test_owner(test_topic_id: owner.id).topic.tap { |t| create(:triage_hold, topic: t) }
    expect { reuse(middle_held.id) }.to raise_error(described_class::Error, /held/)

    bare = create(:topic).tap { |t| create(:triage_run, topic: t, has_test: true) }
    expect { reuse(test_owner(test_topic_id: bare.id).topic_id) }.to raise_error(described_class::Error, /test.patch/)

    chained = test_owner(test_topic_id: middle.id).topic
    expect { reuse(chained.id) }.to raise_error(described_class::Error, /reuses another test/)
    expect(run.reload.status).to eq("claimed")
  end

  it "rejects a reuse that resolves to the run's own thread" do
    test_owner(topic, created_at: 2.days.ago)
    middle = test_owner(test_topic_id: topic.id).topic
    expect { reuse(middle.id) }.to raise_error(described_class::Error, /this thread/)
    expect(run.reload.status).to eq("claimed")
  end

  it "cuts logs to their tail" do
    files = triage_files(@dir, extra: { "logs/17-debug.txt" => "a" * 250_000 + "END" })
    ingest(triage_result, files)
    log = run.files.find_by(name: "logs/17-debug.txt")
    expect(log).to have_attributes(kind: "log", byte_size: 200_000)
    expect(log.body).to end_with("END")
  end

  it "points a reuse of a reusing thread at the original owner" do
    owner = test_owner.topic
    middle = test_owner(test_topic_id: owner.id).topic
    reuse(middle.id)
    expect(run.reload.test_topic_id).to eq(owner.id)
  end

  it "rejects a reused test from a merged thread, and test files with a reused test" do
    owner = create(:topic, merged_into_topic: create(:topic))
    create(:triage_run, topic: owner, has_test: true)
    expect { ingest(triage_result("test" => { "reused_from" => owner.id }), triage_files(@dir).slice("matrix.json")) }
      .to raise_error(described_class::Error, /reused/)
    live = test_owner.topic
    expect { ingest(triage_result("test" => { "reused_from" => live.id }), triage_files(@dir)) }
      .to raise_error(described_class::Error)
  end

  it "rejects a result that is not JSON" do
    expect { ingest("{nope") }.to raise_error(described_class::Error, /invalid JSON/)
    expect { ingest("[1]") }.to raise_error(described_class::Error)
  end

  it "rejects more than 40 files" do
    extra = (1..40).to_h { |i| [ "logs/#{i}.txt", "x" ] }
    expect { ingest(triage_result, triage_files(@dir, extra:)) }.to raise_error(described_class::Error, /files/)
  end

  describe "matrix.json" do
    def with_matrix(body)
      files = triage_files(@dir, extra: { "matrix.json" => body })
      ingest(triage_result, files)
    end

    it "must be JSON" do
      expect { with_matrix("nope") }.to raise_error(described_class::Error, /matrix.json/)
      expect { with_matrix("[]") }.to raise_error(described_class::Error, /matrix.json/)
    end

    it "needs well-formed cells" do
      expect { with_matrix(JSON.dump(triage_matrix("17-debug" => "fail"))) }.to raise_error(described_class::Error, /key/)
      expect { with_matrix(JSON.dump(triage_matrix("17/Debug" => "fail"))) }.to raise_error(described_class::Error, /key/)
      expect { with_matrix(JSON.dump(triage_matrix("17/debug" => "weird"))) }.to raise_error(described_class::Error, /outcome/)
      expect { with_matrix(JSON.dump("cells" => { "17/debug" => 1 })) }.to raise_error(described_class::Error)
      expect { with_matrix(JSON.dump("cells" => [])) }.to raise_error(described_class::Error)
      expect(TriageCheck.count).to eq(0)
    end

    it "keeps version names as reported, and null shas" do
      matrix = triage_matrix("19devel/debug" => "fail", "17/release" => "skip")
      matrix["cells"]["17/release"]["sha"] = nil
      with_matrix(JSON.dump(matrix))
      expect(run.checks.find_by(version: "17").sha).to be_nil
      expect(run.checks.pluck(:version)).to include("19devel")
    end
  end

  it "rejects broken proof files" do
    bad = [ "nope", "[]", JSON.dump("commit" => "a" * 40), JSON.dump("find" => "fix") ]
    %w[points.json bisect.json].product(bad).each do |name, body|
      expect { ingest(triage_result, triage_files(@dir, extra: { name => body })) }.to raise_error(described_class::Error)
    end
    expect { ingest(triage_result, triage_files(@dir, extra: { "custom_builds.json" => "nope" })) }.to raise_error(described_class::Error)
  end

  it "accepts custom_builds.json as array and rejects a trailing newline in a sha" do
    ingest(triage_result, triage_files(@dir, extra: { "custom_builds.json" => "[]" }))
    expect(run.files.pluck(:kind)).to include("builds")
    bad = { "sha" => "d" * 40 + "\n", "version" => "17" }
    expect { ingest(triage_result("fix" => { "status" => "found", "commits" => [ bad ], "evidence" => "e" })) }
      .to raise_error(described_class::Error)
  end

  it "stores duplicate fix commits once" do
    fix = { "sha" => "d" * 40, "version" => "17" }
    ingest(triage_result("fix" => { "status" => "found", "commits" => [ fix, fix.dup ], "evidence" => "e" }))
    expect(run.commits.count).to eq(1)
  end

  it "needs a commit for a found fix" do
    expect { ingest(triage_result("fix" => { "status" => "found", "commits" => [], "evidence" => "e" })) }
      .to raise_error(described_class::Error, /fix/)
  end

  it "raises the first broken cross rule with its message and stores nothing" do
    result = triage_result("verdict" => "already_fixed", "summary" => " ")
    expect { ingest(result) }.to raise_error(described_class::Error, "impact needed exactly with confirmed_bug")
    expect(run.reload.status).to eq("claimed")
    expect(run.files).to be_empty
  end

  describe ".rule_errors" do
    let(:multi) do
      triage_result("verdict" => "multi_report", "repro" => nil, "test" => nil, "impact" => nil, "findings" => [ "a in b" ])
    end

    it "is empty for a result that keeps the rules" do
      expect(described_class.rule_errors(triage_result)).to eq([])
      expect(described_class.rule_errors(multi)).to eq([])
      expect(described_class.rule_errors(triage_result("verdict" => "already_fixed", "impact" => nil))).to eq([])
    end

    it "names every broken rule, in the order validate! checks them" do
      {
        triage_result("verdict" => "already_fixed") => [ "impact needed exactly with confirmed_bug" ],
        triage_result("impact" => nil) => [ "impact needed exactly with confirmed_bug" ],
        triage_result("repro" => nil) => [ "repro must be null exactly with multi_report" ],
        triage_result("findings" => [ "x" ]) => [ "findings must be present exactly with multi_report" ],
        multi.merge("findings" => []) => [ "findings must be present exactly with multi_report" ],
        multi.merge("test" => { "reused_from" => nil }) => [ "multi_report cannot have a test" ],
        triage_result("security" => { "is_security" => true, "attacker" => "a", "lacks" => "", "gains" => "g", "reason" => "" }) =>
          [ "security needs attacker, lacks and gains" ],
        triage_result("summary" => "  \n") => [ "summary is blank" ],
        triage_result("fix" => { "status" => "found", "commits" => [], "evidence" => "e" }) => [ "fix found needs a commit" ],
        triage_result("verdict" => "likely_not_a_bug", "summary" => "") =>
          [ "impact needed exactly with confirmed_bug", "summary is blank" ]
      }.each do |data, errors|
        expect(described_class.rule_errors(data)).to eq(errors), data.inspect
      end
    end
  end

  it "stores introduced_by as bisect when bisect.json agrees" do
    sha = "e" * 40
    files = triage_files(@dir, extra: { "bisect.json" => JSON.dump(bisect("regression", sha[0, 10])) })
    ingest(triage_result("introduced_by" => { "sha" => sha, "version" => "16", "evidence" => "e" }), files)
    expect(run.commits.sole).to have_attributes(role: "introduced", found_by: "bisect", version: "16", commit_id: nil)
  end

  it "does not trust a bisect for the other kind of find" do
    sha = "e" * 40
    files = triage_files(@dir, extra: { "bisect.json" => JSON.dump(bisect("fix", sha)) })
    ingest(triage_result("introduced_by" => { "sha" => sha, "version" => "16", "evidence" => "e" }), files)
    expect(run.commits.sole.found_by).to eq("agent")
  end

  it "does not link a short sha to a commit" do
    create(:commit, sha: "abcdef0" + "1" * 33)
    ingest(triage_result("introduced_by" => { "sha" => "abcdef0", "version" => "16", "evidence" => "e" }))
    expect(run.commits.sole.commit_id).to be_nil
  end

  it "does not trust points.json for an introduced commit" do
    sha = "f" * 40
    points = { "version" => "17", "flavor" => "debug", "commit" => sha, "parent" => "c" * 40, "commit_outcome" => "pass",
               "parent_outcome" => "fail", "signature" => nil, "proven" => true }
    files = triage_files(@dir, extra: { "points.json" => JSON.dump(points) })
    ingest(triage_result("introduced_by" => { "sha" => sha, "version" => "16", "evidence" => "e" }), files)
    expect(run.commits.sole.found_by).to eq("agent")
  end

  it "rejects NUL bytes anywhere, leaving nothing behind" do
    nul = "a\u0000b"
    points = { "version" => nul, "flavor" => "debug", "commit" => "a" * 40, "parent" => "c" * 40, "commit_outcome" => "pass",
               "parent_outcome" => "fail", "signature" => nil, "proven" => true }
    matrix = triage_matrix("17/debug" => "fail")
    matrix["cells"]["17/debug"]["sha"] = nul
    fix = { "status" => "found", "commits" => [ { "sha" => "d" * 40, "version" => nul } ], "evidence" => "e" }
    cases = {
      "fix version" => -> { [ triage_result("fix" => fix), triage_files(@dir) ] },
      "summary" => -> { [ triage_result("summary" => nul), triage_files(@dir) ] },
      "cell sha" => -> { [ triage_result, triage_files(@dir, matrix:) ] },
      "points version" => -> { [ triage_result, triage_files(@dir, extra: { "points.json" => JSON.dump(points) }) ] }
    }
    cases.each do |where, build|
      result, files = build.call
      expect { ingest(result, files) }.to raise_error(described_class::Error, /NUL/), where
    end
    expect([ TriageFile.count, TriageCheck.count, TriageCommit.count ]).to eq([ 0, 0, 0 ])
  end

  it "rejects a blank summary" do
    [ "   ", "\n" ].each do |blank|
      expect { ingest(triage_result("summary" => blank)) }.to raise_error(described_class::Error, /summary/)
    end
  end

  it "checks the uploads before the result" do
    files = triage_files(@dir, extra: { "run.sh" => "x" })
    expect { ingest("{nope", files) }.to raise_error(described_class::Error, /unexpected file/)
    big = JSON.dump(triage_result("summary" => "x" * 600_000))
    expect { ingest(big) }.to raise_error(described_class::Error, /too large/)
  end

  it "leaves the run object clean after a rejected ingest" do
    expect { ingest(triage_result("impact" => nil)) }.to raise_error(described_class::Error)
    expect(run.changed?).to be(false)
    run.finish!(status: "failed", failure_kind: "schema", error: "x")
    expect(run.reload).to have_attributes(status: "failed", verdict: nil, result: nil)
  end

  it "can be retried on the same run object" do
    expect { ingest(triage_result("impact" => nil)) }.to raise_error(described_class::Error)
    ingest
    expect(run.reload.status).to eq("done")
  end

  describe "holds and publishing" do
    let(:security) { { "is_security" => true, "attacker" => "a", "lacks" => "l", "gains" => "g", "reason" => "r" } }

    def next_run
      create(:triage_run, topic:, status: "claimed")
    end

    it "holds a run as dry while publishing is off" do
      ingest
      expect(run.reload).to have_attributes(status: "done", held: "dry", released_at: nil)
      expect(Triage::BotNote.new(topic).note).to be_nil
    end

    it "writes the note when publishing is on" do
      with_env("TRIAGE_PUBLISH" => "1") { ingest(triage_result("summary" => "It crashes.")) }
      expect(run.reload.held).to be_nil
      expect(Triage::BotNote.new(topic).note.body).to eq("@global #reproduced #confirmed-bug #impact-high #has-test\nIt crashes.")
    end

    it "holds a security result with no note and no commit link, and holds the next run too" do
      sha = "a" * 40
      create(:commit, sha:)
      points = { "version" => "17", "flavor" => "debug", "commit" => sha, "parent" => "c" * 40, "commit_outcome" => "pass",
                 "parent_outcome" => "fail", "signature" => { "checks" => [ "x" ] }, "proven" => true }
      files = triage_files(@dir, extra: { "points.json" => JSON.dump(points) })
      with_env("TRIAGE_PUBLISH" => "1") do
        ingest(triage_result("security" => security, "fix" => { "status" => "found", "commits" => [ { "sha" => sha, "version" => "master" } ], "evidence" => "e" }), files)
        expect(run.reload.held).to eq("security")
        expect(run.commits.sole.found_by).to eq("bisect")
        expect(CommitTopic.count).to eq(0)
        expect(Triage::BotNote.new(topic).note).to be_nil

        @run2 = next_run
        path = File.join(@dir, "result2.json")
        File.write(path, JSON.dump(triage_result))
        described_class.new(@run2).call(path, files: triage_files(@dir))
        expect(@run2.reload.held).to eq("security")
        expect(Triage::BotNote.new(topic).note).to be_nil
      end
    end

    it "links a bisect-confirmed fix when it publishes" do
      sha = "a" * 40
      commit = create(:commit, sha:)
      points = { "version" => "17", "flavor" => "debug", "commit" => sha, "parent" => "c" * 40, "commit_outcome" => "pass",
                 "parent_outcome" => "fail", "signature" => { "checks" => [ "x" ] }, "proven" => true }
      files = triage_files(@dir, extra: { "points.json" => JSON.dump(points) })
      with_env("TRIAGE_PUBLISH" => "1") do
        ingest(triage_result("fix" => { "status" => "found", "commits" => [ { "sha" => sha, "version" => "master" } ], "evidence" => "e" }), files)
      end
      expect(CommitTopic.pluck(:commit_id, :topic_id, :source)).to eq([ [ commit.id, topic.id, "triage" ] ])
    end

    it "leaves an older public note as it is when a later run is held" do
      with_env("TRIAGE_PUBLISH" => "1") { ingest(triage_result("summary" => "first")) }
      body = Triage::BotNote.new(topic).note.body
      later = next_run
      path = File.join(@dir, "result2.json")
      File.write(path, JSON.dump(triage_result("summary" => "second", "security" => security)))
      with_env("TRIAGE_PUBLISH" => "1") { described_class.new(later).call(path, files: triage_files(@dir)) }
      expect(later.reload.held).to eq("security")
      expect(Triage::BotNote.new(topic).note.body).to eq(body)
    end

    def assert_matrix(crash)
      matrix = triage_matrix
      matrix["cells"]["17/debug"]["signature"]["crash"] = crash
      matrix
    end

    it "holds a run that fails the same assert as a held thread" do
      held = create(:triage_run, result: triage_result)
      create(:triage_check, triage_run: held, topic: held.topic, signature: { "checks" => [], "crash" => "assert: x", "diff_sha" => nil, "excerpt" => "" })
      create(:triage_hold, topic: held.topic)
      with_env("TRIAGE_PUBLISH" => "1") { ingest(triage_result, triage_files(@dir, matrix: assert_matrix("assert: x"))) }
      expect(run.reload.held).to eq("security")
      expect(TriageHold.active.where(topic_id: topic.id).count).to eq(1)
      expect(TriageLink.sole).to have_attributes(evidence: "same_signature", source: "server")
      expect(Triage::BotNote.new(topic).note).to be_nil
    end

    it "holds a run that matches an older run of a held thread" do
      held_topic = create(:topic)
      first = create(:triage_run, topic: held_topic, held: "security", created_at: 3.days.ago, result: triage_result)
      create(:triage_check, triage_run: first, topic: held_topic, signature: { "checks" => [], "crash" => "assert: x", "diff_sha" => nil, "excerpt" => "" })
      create(:triage_hold, topic: held_topic, triage_run_id: first.id)
      create(:triage_run, topic: held_topic, held: "security", created_at: 1.day.ago, result: triage_result)
      with_env("TRIAGE_PUBLISH" => "1") { ingest(triage_result, triage_files(@dir, matrix: assert_matrix("assert: x"))) }
      expect(run.reload.held).to eq("security")
      expect(TriageLink.count).to eq(0)
      expect(TriageHold.active.where(topic_id: topic.id).count).to eq(1)
      expect(Triage::BotNote.new(topic).note).to be_nil
    end

    it "holds a run whose bisect-confirmed fix matches an older run of a held thread" do
      commit = create(:commit, sha: "a" * 40)
      held_topic = create(:topic)
      first = create(:triage_run, topic: held_topic, held: "security", created_at: 3.days.ago, result: triage_result)
      create(:triage_commit, triage_run: first, topic: held_topic, role: "fix", sha: commit.sha, found_by: "bisect", commit:)
      create(:triage_hold, topic: held_topic, triage_run_id: first.id)
      create(:triage_run, topic: held_topic, held: "security", created_at: 1.day.ago, result: triage_result)
      files = triage_files(@dir, extra: { "points.json" => JSON.dump(points(commit.sha[0, 12])) })
      with_env("TRIAGE_PUBLISH" => "1") { ingest(fixed_by(commit.sha[0, 12]), files) }
      expect(run.reload.held).to eq("security")
      expect(TriageHold.active.where(topic_id: topic.id).count).to eq(1)
      expect(Triage::BotNote.new(topic).note).to be_nil
      expect(CommitTopic.count).to eq(0)
    end

    it "holds a run on a matching assert although an older same_test link to the held thread exists" do
      held = create(:triage_run, result: triage_result)
      create(:triage_check, triage_run: held, topic: held.topic, signature: { "checks" => [], "crash" => "assert: x", "diff_sha" => nil, "excerpt" => "" })
      create(:triage_hold, topic: held.topic)
      TriageLink.upsert_pair!(topic.id, held.topic_id, evidence: "same_test", source: "agent")
      with_env("TRIAGE_PUBLISH" => "1") { ingest(triage_result, triage_files(@dir, matrix: assert_matrix("assert: x"))) }
      expect(run.reload.held).to eq("security")
      expect(TriageLink.sole.evidence).to eq("same_test")
      expect(Triage::BotNote.new(topic).note).to be_nil
    end

    it "holds a run that matches a held thread although their link was dismissed" do
      held = create(:triage_run, result: triage_result)
      create(:triage_check, triage_run: held, topic: held.topic, signature: { "checks" => [], "crash" => "assert: x", "diff_sha" => nil, "excerpt" => "" })
      create(:triage_hold, topic: held.topic)
      Triage::Dismissals.dismiss_link!(topic.id, held.topic_id, by: create(:user, admin: true))
      with_env("TRIAGE_PUBLISH" => "1") { ingest(triage_result, triage_files(@dir, matrix: assert_matrix("assert: x"))) }
      expect(run.reload.held).to eq("security")
      expect(TriageLink.count).to eq(0)
      expect(TriageHold.active.where(topic_id: topic.id).count).to eq(1)
      expect(Triage::BotNote.new(topic).note).to be_nil
    end

    it "does not hold a run that crashes with a plain signal" do
      held = create(:triage_run, result: triage_result)
      create(:triage_check, triage_run: held, topic: held.topic, signature: { "checks" => [], "crash" => "signal: 11", "diff_sha" => nil, "excerpt" => "" })
      create(:triage_hold, topic: held.topic)
      with_env("TRIAGE_PUBLISH" => "1") { ingest(triage_result, triage_files(@dir, matrix: assert_matrix("signal: 11"))) }
      expect(run.reload.held).to be_nil
      expect(TriageLink.count).to eq(0)
    end

    it "leaves no link behind when the ingest fails after linking" do
      other = create(:triage_run, result: triage_result)
      allow(Triage::Publisher).to receive(:call).and_raise(ActiveRecord::RecordInvalid)
      expect do
        ingest(triage_result("same_as" => [ { "topic_id" => other.topic_id, "evidence" => "judged", "reason" => "r" } ]))
      end.to raise_error(described_class::Error)
      expect(TriageLink.count).to eq(0)
    end

    it "leaves the run clean when publishing fails" do
      allow(Triage::Publisher).to receive(:call).and_raise(ActiveRecord::RecordInvalid)
      expect { ingest }.to raise_error(described_class::Error)
      expect(run.changed?).to be(false)
      expect(run.reload).to have_attributes(status: "claimed", held: nil)
      expect(TriageHold.count).to eq(0)
    end
  end

  describe ".tags_for" do
    def tags(**attrs)
      described_class.tags_for(build(:triage_run, **attrs))
    end

    it "maps each repro status" do
      { "reproduced" => "reproduced", "not_reproduced" => "not-reproduced", "unclear" => "repro-unclear",
        "not_possible" => "repro-not-possible" }.each do |status, tag|
        expect(tags(repro_status: status, verdict: "needs_info")).to eq([ tag, "needs-info" ])
      end
      expect(tags(repro_status: nil, verdict: "needs_info")).to eq(%w[needs-info])
    end

    it "adds hardening in order" do
      expect(tags(repro_status: "reproduced", verdict: "confirmed_bug", impact: "low", hardening: true, regression: true, has_test: true))
        .to eq(%w[reproduced confirmed-bug impact-low hardening regression has-test])
    end
  end
end
