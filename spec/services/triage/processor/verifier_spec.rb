require "rails_helper"
require "tmpdir"
require "digest"

RSpec.describe Triage::Processor::Verifier do
  let(:tmp) { Dir.mktmpdir("verifier") }
  let(:root) { File.join(tmp, "root") }
  let(:paths) { Triage::Processor::Paths.new(root: root, topic_id: 7, run_id: "r-1").create! }
  let(:job) { paths.job_dir }
  let(:overrides) { {} }
  let(:config) do
    values = Triage::Processor::Config.load.then do |c|
      Triage::Processor::Config::CHECKS.keys.reject { |k| k == :model }.to_h { |k| [ k, c.public_send(k) ] }
    end
    Triage::Processor::Config.new(values.merge(matrix_timeout_s: 111, points_timeout_s: 222, bisect_timeout_s: 333).merge(overrides))
  end
  let(:box) do
    Class.new do
      attr_reader :calls

      def initialize
        @calls = []
        @steps = {}
      end

      def on(tag, &block)
        @steps[tag] = block
      end

      def mechanical(**kw)
        @calls << kw
        @steps.fetch(tag(kw)) { raise "unexpected step #{kw[:name]}" }.call(kw)
      end

      def tags = @calls.map { |kw| tag(kw) }

      private

      def tag(kw) = kw[:name].delete_prefix("triage-r-1-v-")
    end.new
  end
  let(:verifier) { described_class.new(config: config, agy_box: box) }
  let(:cap) { Triage::Ingestor::MAX_FILE_BYTES }
  let(:patch_text) { "From 1 Mon Sep 17 00:00:00 2001\nSubject: [PATCH] Add test hackorum_t7\n" }
  let(:expected) { { "17/debug" => "fail", "18/debug" => "fail", "19/debug" => "pass" } }
  let(:cells) do
    { "17/debug" => cell("fail", signature: signature), "18/debug" => cell("fail", signature: signature),
      "19/debug" => cell("pass"), "13/debug" => cell("n/a", reason: "feature added in 14") }
  end
  let(:targets) { nil }
  let(:signature) { { "checks" => [ "bug" ], "crash" => nil, "diff_sha" => "abc", "excerpt" => "not ok 1 - bug" } }
  let(:test_field) { { "reused_from" => nil } }
  let(:fix) { { "status" => "none_found", "commits" => [], "evidence" => "" } }
  let(:introduced_by) { nil }
  let(:result) { { "verdict" => "confirmed_bug", "test" => test_field, "fix" => fix, "introduced_by" => introduced_by } }
  let(:sha_a) { "a1" * 20 }
  let(:sha_b) { "b2" * 20 }
  let(:sha_c) { "c3" * 20 }

  before do
    box.on("pack") do
      File.write(job_file("test.patch"), patch_text)
      ran
    end
    box.on("matrix") { ran(write_matrix(cells)) }
  end

  after { FileUtils.remove_entry(tmp) }

  def verify(res = result)
    write_env(targets || cells.keys)
    verifier.call(paths, res)
  end

  def write_env(list)
    installs = list.map { |t| { "target" => t, "version" => t.split("/").first, "sha" => "abc", "state" => "ok" } }
    File.write(paths.verify_env_file, JSON.generate("topic_id" => "7", "run_id" => "r-1", "installs" => installs, "limits" => {}))
  end

  def ran(code = 0, timed_out: false, aborted: false)
    Triage::Processor::ContainerRun::Result.new(exit_code: code, timed_out: timed_out, aborted: aborted, duration_s: 1.0)
  end

  def cell(outcome, signature: nil, reason: nil)
    { "outcome" => outcome, "signature" => signature, "sha" => "abc", "duration_s" => 1.0, "custom" => false,
      "log" => "work/x/log.txt", "reason" => reason }
  end

  def manifest(expected = self.expected, needs: nil)
    { "kind" => "tap", "module" => "hackorum_t7", "tests" => [ "001_bug" ], "bug_checks" => [ "bug" ], "expected" => expected,
      "needs" => needs }.compact
  end

  def manifest_json(expected = self.expected, needs: nil) = JSON.pretty_generate(manifest(expected, needs:))

  def write_own_test(dir = File.join(job, "test"), body: manifest_json)
    FileUtils.mkdir_p(File.join(dir, "t"))
    File.write(File.join(dir, "test.json"), body)
    File.write(File.join(dir, "t", "001_bug.pl"), "ok(1);\n")
  end

  def matrix_body(cells, expected: self.expected, mismatches: nil)
    mismatches ||= cells.filter_map do |target, c|
      declared = expected.fetch(target, "unknown")
      next if c["outcome"] == "n/a" || declared == "unknown" || declared == c["outcome"]
      { "target" => target, "declared" => declared, "actual" => c["outcome"] }
    end
    JSON.generate("module" => "hackorum_t7", "cells" => cells, "mismatches" => mismatches)
  end

  def write_matrix(cells, **kw)
    body = matrix_body(cells, **kw)
    File.write(job_file("matrix.json"), body)
    JSON.parse(body)["mismatches"].any? ? 3 : 0
  end

  def points_body(version: "17", flavor: "debug", commit: sha_a, parent: "pass", at: "pass", proven: nil)
    JSON.generate("version" => version, "flavor" => flavor, "commit" => commit, "parent" => "0" * 40,
                  "commit_outcome" => at, "parent_outcome" => parent, "signature" => nil,
                  "proven" => proven.nil? ? (parent == "fail" && at == "pass") : proven)
  end

  def job_file(name) = File.join(job, name)

  def verified_file(name) = File.join(described_class.verified_dir(paths), name)

  def present?(path) = File.exist?(path) || File.symlink?(path)

  def uploaded(outcome, res = result)
    Triage::Processor::Uploads.new(config: config).collect(paths, res, outcome, last_turn: 1)
  end

  def build_bundle(tests)
    stage = File.join(tmp, "stage")
    FileUtils.rm_rf(stage)
    tests.each do |id, files|
      dir = File.join(stage, "candidates", id.to_s)
      FileUtils.mkdir_p(dir)
      files.each { |name, body| File.write(File.join(dir, name), body) }
    end
    File.write(File.join(stage, "README.md"), "bundle\n")
    system("tar", "-czf", paths.bundle, "-C", stage, ".", exception: true)
  end

  def sha256(text) = Digest::SHA256.hexdigest(text)

  it "raises without a control dir" do
    FileUtils.rm_rf(paths.ctl_dir)
    expect { verifier.call(paths, result) }.to raise_error(described_class::Error)
  end

  context "without a test" do
    let(:test_field) { nil }

    it "is :none, removes the agent's proof files and runs nothing" do
      File.write(job_file("points.json"), JSON.generate("commit" => sha_a))
      File.write(job_file("bisect.json"), JSON.generate("first" => sha_a))
      outcome = verify
      expect(outcome.status).to eq(:none)
      expect(present?(job_file("points.json"))).to be(false)
      expect(present?(job_file("bisect.json"))).to be(false)
      expect(box.calls).to be_empty
    end

    it "writes null hashes and is unchanged even with leftover test files" do
      write_own_test
      File.write(job_file("test.patch"), patch_text)
      verify
      expect(JSON.parse(File.read(paths.verified))).to eq(described_class::VERIFIED_FILES.index_with(nil).merge("test/" => nil))
      expect(Dir.children(described_class.verified_dir(paths))).to eq([])
      expect(verifier.unchanged?(paths)).to be(true)
    end
  end

  context "with an own test" do
    before { write_own_test }

    it "packs after removing the old test.patch, runs the matrix and is :ok" do
      File.write(job_file("test.patch"), "old patch\n")
      before_pack = :unset
      box.on("pack") do
        before_pack = present?(job_file("test.patch"))
        File.write(job_file("test.patch"), patch_text)
        ran
      end
      outcome = verify
      expect(before_pack).to be(false)
      expect(box.tags).to eq(%w[pack matrix])
      expect(outcome.status).to eq(:ok)
      expect(outcome.matrix["cells"].keys).to eq(cells.keys)
      expect(outcome.mismatches).to eq([])
      expect(outcome.unknown).to eq([])
      expect(outcome.points).to be_nil
      expect(outcome.bisect).to be_nil
      expect(File.read(job_file("test.patch"))).to eq(patch_text)
    end

    it "copies the accepted files to the verified dir" do
      File.write(job_file("debug.patch"), "debug\n")
      outcome = verify
      dir = described_class.verified_dir(paths)
      expect(File.stat(dir).mode & 0o777).to eq(0o700)
      expect(Dir.children(dir).sort).to eq(%w[debug.patch matrix.json test.json test.patch])
      expect(File.read(verified_file("test.json"))).to eq(manifest_json)
      expect(File.read(verified_file("test.patch"))).to eq(patch_text)
      expect(File.read(verified_file("debug.patch"))).to eq("debug\n")
      expect(JSON.parse(File.read(verified_file("matrix.json")))).to eq(outcome.matrix)
    end

    it "removes a test.patch symlink before the pack and uses the fresh file" do
      outside = File.join(tmp, "elsewhere.patch")
      File.write(outside, "outside\n")
      File.symlink(outside, job_file("test.patch"))
      seen = :unset
      box.on("pack") do
        seen = present?(job_file("test.patch"))
        File.write(job_file("test.patch"), patch_text)
        ran
      end
      expect(verify.status).to eq(:ok)
      expect(seen).to be(false)
      expect(File.read(outside)).to eq("outside\n")
      expect(File.lstat(job_file("test.patch")).file?).to be(true)
      expect(File.read(verified_file("test.patch"))).to eq(patch_text)
    end

    it "is :invalid with the stderr tail when the pack fails, and leaves no stale test.patch" do
      File.write(job_file("test.patch"), "stale\n")
      box.on("pack") do |kw|
        File.write(kw[:err], "#{"noise\n" * 400}module must match hackorum_t<digits>\n")
        ran(2)
      end
      outcome = verify
      expect(outcome.status).to eq(:invalid)
      expect(outcome.message).to include("module must match hackorum_t<digits>")
      expect(outcome.message.size).to be <= 2000
      expect(present?(job_file("test.patch"))).to be(false)
      expect(box.tags).to eq(%w[pack])
    end

    it "is :invalid when the pack times out" do
      box.on("pack") do
        File.write(job_file("test.patch"), patch_text)
        ran(nil, timed_out: true)
      end
      expect(verify.status).to eq(:invalid)
      expect(present?(job_file("test.patch"))).to be(false)
    end

    it "is :invalid when the pack leaves a symlink as test.patch" do
      box.on("pack") do
        File.write(File.join(tmp, "p"), patch_text)
        File.symlink(File.join(tmp, "p"), job_file("test.patch"))
        ran
      end
      expect(verify.status).to eq(:invalid)
      expect(box.tags).to eq(%w[pack])
    end

    it "is :invalid naming the file and the limit for a test.patch over the server cap" do
      box.on("pack") do
        File.write(job_file("test.patch"), "x" * (cap + 1))
        ran
      end
      outcome = verify
      expect(outcome.status).to eq(:invalid)
      expect(outcome.message).to include("test.patch", cap.to_s)
      expect(present?(job_file("test.patch"))).to be(false)
      expect(box.tags).to eq(%w[pack])
    end

    it "is :invalid for test/test.json over the cap, before any step" do
      File.write(File.join(job, "test", "test.json"), "x" * (cap + 1))
      outcome = verify
      expect(outcome.status).to eq(:invalid)
      expect(outcome.message).to include("test/test.json", cap.to_s)
      expect(box.calls).to be_empty
    end

    it "is :invalid for debug.patch over the cap, before any step" do
      File.write(job_file("debug.patch"), "x" * (cap + 1))
      outcome = verify
      expect(outcome.status).to eq(:invalid)
      expect(outcome.message).to include("debug.patch", cap.to_s)
      expect(box.calls).to be_empty
    end

    it "is :invalid when the manifest needs debug.patch and there is none, before any step" do
      write_own_test(body: manifest_json(needs: { "debug_patch" => true }))
      outcome = verify
      expect(outcome.status).to eq(:invalid)
      expect(outcome.message).to include("the manifest needs debug.patch")
      expect(box.calls).to be_empty
    end

    it "is :invalid when the manifest needs debug.patch and it is a symlink" do
      write_own_test(body: manifest_json(needs: { "debug_patch" => true }))
      File.write(File.join(tmp, "d"), "debug\n")
      File.symlink(File.join(tmp, "d"), job_file("debug.patch"))
      outcome = verify
      expect(outcome.status).to eq(:invalid)
      expect(outcome.message).to include("the manifest needs debug.patch")
      expect(box.calls).to be_empty
    end

    it "is :invalid when debug.patch is not a regular file" do
      Dir.mkdir(job_file("debug.patch"))
      outcome = verify
      expect(outcome.status).to eq(:invalid)
      expect(outcome.message).to include("debug.patch is not a regular file")
      expect(box.calls).to be_empty
    end

    it "is :mismatch with the list it computes from the cells and the manifest" do
      cells["18/debug"] = cell("pass")
      box.on("matrix") { ran(write_matrix(cells, mismatches: [])) }
      outcome = verify
      expect(outcome.status).to eq(:mismatch)
      expect(outcome.mismatches).to eq([ { "target" => "18/debug", "declared" => "fail", "actual" => "pass" } ])
      expect(outcome.message).to include("18/debug")
    end

    it "ignores the mismatches list in the file" do
      bogus = [ { "target" => "19/debug", "declared" => "fail", "actual" => "pass" } ]
      box.on("matrix") { ran(write_matrix(cells, mismatches: bogus)) }
      outcome = verify
      expect(outcome.status).to eq(:ok)
      expect(outcome.mismatches).to eq([])
    end

    it "is :unknown when cells that ran have no declared outcome" do
      expected["master/debug"] = "unknown"
      cells["master/debug"] = cell("fail")
      cells["master/release"] = cell("pass")
      cells["12/debug"] = cell("n/a", reason: "too old")
      outcome = verify
      expect(outcome.status).to eq(:unknown)
      expect(outcome.unknown).to eq(%w[master/debug master/release])
      expect(outcome.mismatches).to eq([])
    end

    it "is :invalid when every cell is n/a" do
      cells.transform_values! { cell("n/a", reason: "not here") }
      outcome = verify
      expect(outcome.status).to eq(:invalid)
      expect(outcome.message).to include("not applicable on every version")
    end

    it "computes the status from the file, not from the exit code" do
      box.on("matrix") do
        write_matrix(cells)
        ran(3)
      end
      expect(verify.status).to eq(:ok)
    end

    it "is :failed when matrix.json was not rewritten by the run" do
      write_matrix(cells)
      File.utime(Time.now - 3600, Time.now - 3600, job_file("matrix.json"))
      box.on("matrix") { ran }
      outcome = verify
      expect(outcome.status).to eq(:failed)
      expect(outcome.matrix).to be_nil
      expect(present?(job_file("matrix.json"))).to be(false)
    end

    it "is :failed when the agent left matrix.json as a symlink to a passing matrix and the step writes nothing" do
      good = File.join(tmp, "good.json")
      File.write(good, matrix_body(cells))
      File.symlink(good, job_file("matrix.json"))
      box.on("matrix") { ran }
      expect(verify.status).to eq(:failed)
      expect(File.exist?(good)).to be(true)
    end

    it "is :failed when the step leaves matrix.json as a symlink" do
      good = File.join(tmp, "good.json")
      File.write(good, matrix_body(cells))
      box.on("matrix") do
        File.symlink(good, job_file("matrix.json"))
        ran
      end
      expect(verify.status).to eq(:failed)
    end

    it "is :invalid for a matrix.json over the server cap" do
      [ cap + 1, 5 * 1024 * 1024 ].each do |bytes|
        box.on("matrix") do
          File.write(job_file("matrix.json"), JSON.generate("cells" => cells, "pad" => "x" * bytes))
          ran
        end
        outcome = verify
        expect(outcome.status).to eq(:invalid)
        expect(outcome.message).to eq("matrix.json is over #{cap} bytes: the test's failure output is too long")
      end
    end

    it "is :failed when the matrix times out" do
      box.on("matrix") do
        write_matrix(cells)
        ran(nil, timed_out: true)
      end
      expect(verify.status).to eq(:failed)
    end

    it "is :failed when the matrix is aborted" do
      box.on("matrix") { ran(nil, aborted: true) }
      expect(verify.status).to eq(:failed)
    end

    it "is :failed when the matrix exits 2, even with a valid matrix.json" do
      box.on("matrix") do
        write_matrix(cells)
        ran(2)
      end
      outcome = verify
      expect(outcome.status).to eq(:failed)
      expect(present?(verified_file("matrix.json"))).to be(false)
    end

    it "is :failed with the stderr tail when the matrix writes no file" do
      box.on("matrix") do |kw|
        File.write(kw[:err], "missing /job/debug.patch\n")
        ran(2)
      end
      outcome = verify
      expect(outcome.status).to eq(:failed)
      expect(outcome.message).to include("missing /job/debug.patch")
    end

    it "is :failed for a matrix.json that is not JSON, has no cells object or a cell without an outcome" do
      [ "{not json", JSON.generate("cells" => []), JSON.generate("cells" => cells.merge("19/debug" => "pass")) ].each do |body|
        box.on("matrix") do
          File.write(job_file("matrix.json"), body)
          ran
        end
        expect(verify.status).to eq(:failed)
      end
    end

    context "when the cells are not the installs" do
      let(:targets) { %w[17/debug 18/debug 19/debug 13/debug 20/debug] }

      it "is :failed" do
        outcome = verify
        expect(outcome.status).to eq(:failed)
        expect(outcome.message).to eq("matrix.json does not list the installs")
      end
    end

    it "is :failed for a matrix with an extra cell, no cells, or more than 200 cells" do
      many = (1..201).to_h { |i| [ "v#{i}/debug", cell("fail") ] }
      [ [ cells.merge("20/debug" => cell("pass")), cells.keys ], [ {}, cells.keys ], [ many, many.keys ] ].each do |matrix_cells, listed|
        box.on("matrix") { ran(write_matrix(matrix_cells)) }
        write_env(listed)
        expect(verifier.call(paths, result).status).to eq(:failed)
      end
    end

    it "is :failed without installs in env.verify.json" do
      outcome = verifier.call(paths, result)
      expect(outcome.status).to eq(:failed)
      expect(outcome.message).to include("env.verify.json")
      expect(box.tags).to eq(%w[pack])
    end

    it "is :failed when the container can not start" do
      box.on("matrix") { raise Errno::ENOENT, "podman" }
      outcome = verify
      expect(outcome.status).to eq(:failed)
      expect(outcome.message).to include("podman")
    end

    it "keeps the packed test.patch as verified copy when the matrix step rewrites the job's one" do
      box.on("matrix") do
        File.write(job_file("test.patch"), "rewritten by the test\n")
        ran(write_matrix(cells))
      end
      expect(verify.status).to eq(:ok)
      expect(File.read(verified_file("test.patch"))).to eq(patch_text)
      expect(verifier.unchanged?(paths)).to be(false)
    end

    it "gives every mechanical run the verify env file, its tag name, files and limit" do
      result["fix"] = { "status" => "found", "commits" => [ { "sha" => sha_a, "version" => "17" } ], "evidence" => "" }
      result["introduced_by"] = { "sha" => sha_c, "version" => "17", "evidence" => "" }
      File.write(job_file("bisect.json"), JSON.generate("find" => "regression", "version" => "17", "flavor" => "debug",
                                                         "old" => sha_a, "new" => sha_b, "first" => sha_c))
      box.on("points") { ran(1) }
      box.on("bisect") { ran(1) }
      verify
      expect(box.calls).to all(include(job_dir: paths.job_dir, env_file: paths.verify_env_file))
      expect(box.calls.map { |c| [ c[:name], c[:timeout], c[:out], c[:err], c[:cmd].first(2) ] }).to eq(
        %w[pack matrix points bisect].zip([ 600, 111, 222, 333 ]).map do |tag, limit|
          [ "triage-r-1-v-#{tag}", limit, File.join(paths.ctl_dir, "verify-#{tag}.out"),
            File.join(paths.ctl_dir, "verify-#{tag}.err"), [ "pgt", tag ] ]
        end
      )
    end
  end

  it "is :invalid when test/test.json is a symlink out of the job dir, and reads nothing through it" do
    outside = File.join(tmp, "outside.json")
    File.write(outside, manifest_json)
    link = File.join(job, "test", "test.json")
    FileUtils.mkdir_p(File.dirname(link))
    File.symlink(outside, link)
    allow(File).to receive(:open).and_call_original
    outcome = verify
    expect(outcome.status).to eq(:invalid)
    expect(outcome.message).to include("test/test.json is missing or not a regular file")
    expect(box.calls).to be_empty
    expect(File).not_to have_received(:open).with(outside, any_args)
    expect(File).not_to have_received(:open).with(link, any_args)
  end

  it "is :invalid when test is a symlink to another directory with a valid manifest" do
    other = File.join(tmp, "other")
    write_own_test(other)
    File.symlink(other, File.join(job, "test"))
    outcome = verify
    expect(outcome.status).to eq(:invalid)
    expect(outcome.message).to include("test/ must be a directory in the job dir")
    expect(box.calls).to be_empty
  end

  context "with a reused test" do
    let(:test_field) { { "reused_from" => 42 } }
    let(:stored_manifest) { manifest_json.sub("hackorum_t7", "hackorum_t42") }
    let(:stored) { { "test.json" => stored_manifest, "test.patch" => "stored patch\n" } }
    let(:seen) { {} }

    before do
      build_bundle(42 => stored, 44 => { "test.json" => stored_manifest })
      FileUtils.mkdir_p(File.join(job, "candidates", "42"))
      File.write(File.join(job, "candidates", "42", "test.json"), manifest_json)
      File.write(File.join(job, "candidates", "42", "test.patch"), "agent candidate patch\n")
      write_own_test
      File.write(job_file("test.patch"), "agent patch\n")
      File.write(job_file("debug.patch"), "agent debug\n")
      box.on("matrix") do
        seen.merge!(manifest: File.read(File.join(job, "test", "test.json")), patch: File.read(job_file("test.patch")),
                    debug: present?(job_file("debug.patch")) && File.read(job_file("debug.patch")),
                    children: Dir.children(File.join(job, "test")))
        ran(write_matrix(cells))
      end
    end

    it "takes the files from the bundle, not from the job dir, and does not pack" do
      outcome = verify
      expect(outcome.status).to eq(:ok)
      expect(box.tags).to eq(%w[matrix])
      expect(seen).to eq(manifest: stored_manifest, patch: "stored patch\n", debug: false, children: [ "test.json" ])
      expect(present?(job_file("debug.patch"))).to be(false)
      expect(File.read(verified_file("test.json"))).to eq(stored_manifest)
      expect(File.read(verified_file("test.patch"))).to eq("stored patch\n")
      expect(present?(verified_file("debug.patch"))).to be(false)
      expect(verifier.unchanged?(paths)).to be(true)
      expect(uploaded(outcome).keys).to eq(%w[matrix.json])
    end

    it "places the stored debug.patch" do
      stored["debug.patch"] = "stored debug\n"
      build_bundle(42 => stored)
      verify
      expect(seen[:debug]).to eq("stored debug\n")
      expect(File.read(verified_file("debug.patch"))).to eq("stored debug\n")
    end

    it "reports a difference from the stored outcomes as :unknown, never :mismatch" do
      cells["18/debug"] = cell("pass")
      outcome = verify
      expect(outcome.status).to eq(:unknown)
      expect(outcome.mismatches).to eq([ { "target" => "18/debug", "declared" => "fail", "actual" => "pass" } ])
      expect(outcome.message).to include("stored outcomes differ")
      expect(described_class.feedback(outcome)).to include("18/debug: declared fail, measured pass")
    end

    it "replaces a test symlink without touching its target" do
      FileUtils.rm_rf(File.join(job, "test"))
      other = File.join(tmp, "other")
      write_own_test(other)
      File.symlink(other, File.join(job, "test"))
      expect(verify.status).to eq(:ok)
      expect(File.lstat(File.join(job, "test")).directory?).to be(true)
      expect(File.read(File.join(other, "test.json"))).to eq(manifest_json)
    end

    it "is :invalid for an id without a test in the bundle" do
      result["test"] = { "reused_from" => 43 }
      outcome = verify
      expect(outcome.status).to eq(:invalid)
      expect(outcome.message).to include("43")
      expect(box.calls).to be_empty
    end

    it "is :invalid when the stored test has no test.patch" do
      result["test"] = { "reused_from" => 44 }
      expect(verify.status).to eq(:invalid)
      expect(box.calls).to be_empty
    end

    it "is :failed when tar can not be run" do
      stub_const("Triage::Processor::Verifier::TAR", File.join(tmp, "no-such-tar"))
      outcome = verify
      expect(outcome.status).to eq(:failed)
      expect(outcome.message).to include("could not be run")
      expect(box.calls).to be_empty
    end

    it "is :failed without a bundle" do
      File.unlink(paths.bundle)
      expect(verify.status).to eq(:failed)
      expect(box.calls).to be_empty
    end
  end

  context "with a fix found" do
    let(:fix) do
      { "status" => "found", "commits" => [ { "sha" => sha_a, "version" => "17" }, { "sha" => sha_b, "version" => "16" } ],
        "evidence" => "two points" }
    end
    let(:points_cmds) { [] }

    before do
      write_own_test
      box.on("points") do |kw|
        points_cmds << kw[:cmd]
        args = kw[:cmd].drop(2).each_slice(2).to_h
        File.write(job_file("points.json"), points_body(version: args["--version"], flavor: args["--flavor"],
                                                        commit: args["--commit"], parent: "fail", at: "pass"))
        ran
      end
    end

    it "runs pgt points with the version and sha of the first commit of the result" do
      outcome = verify
      expect(points_cmds).to eq([ [ "pgt", "points", "--version", "17", "--commit", sha_a, "--flavor", "debug" ] ])
      expect(outcome.status).to eq(:ok)
      expect(outcome.points).to include("commit" => sha_a, "proven" => true)
      expect(JSON.parse(File.read(verified_file("points.json")))).to eq(outcome.points)
    end

    it "takes the commit and the flavor the agent's points.json named" do
      File.write(job_file("points.json"), JSON.generate("version" => "16", "flavor" => "release", "commit" => sha_b[0, 10]))
      verify
      expect(points_cmds).to eq([ [ "pgt", "points", "--version", "16", "--commit", sha_b, "--flavor", "release" ] ])
    end

    context "when a call is aborted" do
      let(:agent_points) { { "version" => "16", "flavor" => "release", "commit" => sha_b[0, 10] } }
      let(:saved) { -> { JSON.parse(File.read(File.join(paths.ctl_dir, "agent-proofs.json"))) } }

      before do
        File.write(job_file("points.json"), JSON.generate(agent_points))
        box.on("points") do |kw|
          points_cmds << kw[:cmd]
          ran(nil, aborted: true)
        end
        expect(verify.points).to be_nil
        expect(present?(job_file("points.json"))).to be(false)
      end

      it "proves with the agent's saved arguments on a later call without its points.json" do
        box.on("points") do |kw|
          points_cmds << kw[:cmd]
          File.write(job_file("points.json"), points_body(version: "16", flavor: "release", commit: sha_b, parent: "fail", at: "pass"))
          ran
        end
        outcome = verify
        expect(points_cmds).to eq([ [ "pgt", "points", "--version", "16", "--commit", sha_b, "--flavor", "release" ] ] * 2)
        expect(outcome.points).to include("proven" => true)
        expect(saved.call).to eq("points.json" => agent_points, "bisect.json" => {})
      end

      it "takes a fresh points.json of the agent over the saved arguments" do
        File.write(job_file("points.json"), JSON.generate("version" => "17", "commit" => sha_a))
        verify
        expect(points_cmds.last).to eq([ "pgt", "points", "--version", "17", "--commit", sha_a, "--flavor", "debug" ])
        expect(saved.call["points.json"]).to eq("version" => "17", "commit" => sha_a)
      end
    end

    it "proves on debug when the agent's run named a commit that is not listed" do
      File.write(job_file("points.json"), JSON.generate("version" => "16", "flavor" => "release", "commit" => sha_c))
      verify
      expect(points_cmds).to eq([ [ "pgt", "points", "--version", "17", "--commit", sha_a, "--flavor", "debug" ] ])
    end

    it "does not use agent values with other characters or a sha shorter than 8" do
      [ { "version" => "1 6", "flavor" => "fast", "commit" => "--help" }, { "version" => "16", "commit" => sha_b[0, 7] } ].each do |agent|
        File.write(job_file("points.json"), JSON.generate(agent))
        verify
      end
      expect(points_cmds).to eq([ [ "pgt", "points", "--version", "17", "--commit", sha_a, "--flavor", "debug" ] ] * 2)
    end

    it "skips the proof when the commit of the result has a bad version or sha" do
      [ { "sha" => sha_a, "version" => "1 7" }, { "sha" => sha_a, "version" => "-h" }, { "sha" => "zzzzzzzz", "version" => "17" },
        { "sha" => "a1b2c3d", "version" => "17" } ].each do |commit|
        fix["commits"] = [ commit ]
        outcome = verify
        expect(outcome.status).to eq(:ok)
        expect(outcome.points).to be_nil
      end
      expect(points_cmds).to be_empty
    end

    it "leaves points nil and the status unchanged when the step fails" do
      File.write(job_file("points.json"), JSON.generate("commit" => sha_a))
      box.on("points") do
        File.write(job_file("points.json"), points_body(parent: "fail", at: "pass"))
        ran(2)
      end
      outcome = verify
      expect(outcome.status).to eq(:ok)
      expect(outcome.points).to be_nil
      expect(present?(job_file("points.json"))).to be(false)
      expect(present?(verified_file("points.json"))).to be(false)
    end

    it "leaves points nil when the step times out" do
      box.on("points") do
        File.write(job_file("points.json"), points_body(parent: "fail", at: "pass"))
        ran(nil, timed_out: true)
      end
      outcome = verify
      expect(outcome.points).to be_nil
      expect(present?(job_file("points.json"))).to be(false)
    end

    {
      "another commit" => { commit: "d4" * 20 },
      "another version" => { version: "16" },
      "another flavor" => { flavor: "release" },
      "a proven flag that does not match the outcomes" => { parent: "pass", at: "pass", proven: true }
    }.each do |what, change|
      it "does not accept a fresh points.json about #{what}" do
        box.on("points") do
          File.write(job_file("points.json"), points_body(**{ parent: "fail", at: "pass" }.merge(change)))
          ran
        end
        outcome = verify
        expect(outcome.points).to be_nil
        expect(present?(verified_file("points.json"))).to be(false)
      end
    end

    it "does not accept a fresh points.json over the cap" do
      box.on("points") do
        File.write(job_file("points.json"), JSON.generate(JSON.parse(points_body(parent: "fail", at: "pass")).merge("pad" => "x" * cap)))
        ran
      end
      expect(verify.points).to be_nil
    end

    it "does not accept a points.json the test planted during the matrix when the step writes nothing" do
      box.on("matrix") do
        File.write(job_file("points.json"), points_body(parent: "fail", at: "pass"))
        ran(write_matrix(cells))
      end
      box.on("points") { ran }
      outcome = verify
      expect(outcome.points).to be_nil
      expect(present?(job_file("points.json"))).to be(false)
      expect(present?(verified_file("points.json"))).to be(false)
    end

    it "keeps the measured matrix when the points step rewrites the job's matrix.json" do
      measured = nil
      box.on("matrix") do
        code = write_matrix(cells)
        measured = File.read(job_file("matrix.json"))
        ran(code)
      end
      box.on("points") do
        write_matrix(cells.transform_values { cell("fail") })
        File.write(job_file("points.json"), points_body(parent: "fail", at: "pass"))
        ran
      end
      outcome = verify
      expect(outcome.matrix).to eq(JSON.parse(measured))
      expect(File.read(verified_file("matrix.json"))).to eq(measured)
      expect(File.read(uploaded(outcome)["matrix.json"])).to eq(measured)
    end

    it "does not prove when the matrix failed" do
      box.on("matrix") { ran(2) }
      outcome = verify
      expect(outcome.status).to eq(:failed)
      expect(points_cmds).to be_empty
    end

    it "runs no proof step for a fix of a wrong type" do
      [ "found", { "status" => "found", "commits" => "abc" }, { "status" => "found", "commits" => [ "abc" ] } ].each do |bad|
        result["fix"] = bad
        expect(verify.status).to eq(:ok)
      end
      expect(points_cmds).to be_empty
    end
  end

  context "with an introducing commit" do
    let(:introduced_by) { { "sha" => sha_c[0, 12], "version" => "17", "evidence" => "bisect" } }
    let(:agent_bisect) do
      { "find" => "regression", "version" => "17", "flavor" => "debug", "old" => sha_a, "new" => sha_b, "first" => sha_c,
        "reason" => nil, "steps" => [] }
    end
    let(:fresh_bisect) { agent_bisect.merge("steps" => [ { "sha" => sha_a, "outcome" => "pass" } ]) }
    let(:bisect_cmds) { [] }

    before do
      write_own_test
      File.write(job_file("bisect.json"), JSON.generate(agent_bisect))
      box.on("bisect") do |kw|
        bisect_cmds << kw[:cmd]
        File.write(job_file("bisect.json"), JSON.generate(fresh_bisect))
        ran
      end
    end

    it "reruns the bisect with the agent's arguments and keeps the same commit" do
      outcome = verify
      expect(bisect_cmds).to eq([ [ "pgt", "bisect", "--version", "17", "--old", sha_a, "--new", sha_b, "--find", "regression",
                                    "--flavor", "debug" ] ])
      expect(outcome.bisect).to include("first" => sha_c, "steps" => [ { "sha" => sha_a, "outcome" => "pass" } ])
      expect(JSON.parse(File.read(job_file("bisect.json")))).to eq(outcome.bisect)
      expect(JSON.parse(File.read(verified_file("bisect.json")))).to eq(outcome.bisect)
    end

    {
      "another commit" => { "first" => "d4" * 20 },
      "another old end" => { "old" => "e5" * 20 },
      "another new end" => { "new" => "e5" * 20 },
      "another version" => { "version" => "16" },
      "another flavor" => { "flavor" => "release" },
      "a fix search" => { "find" => "fix" }
    }.each do |what, change|
      context "when the rerun reports #{what}" do
        let(:fresh_bisect) { agent_bisect.merge("steps" => [ { "sha" => sha_a, "outcome" => "pass" } ]).merge(change) }

        it "deletes bisect.json" do
          outcome = verify
          expect(bisect_cmds.size).to eq(1)
          expect(outcome.bisect).to be_nil
          expect(present?(job_file("bisect.json"))).to be(false)
          expect(present?(verified_file("bisect.json"))).to be(false)
        end
      end
    end

    context "when verify_bisect is off" do
      let(:overrides) { { verify_bisect: false } }

      it "runs nothing and deletes the agent's file" do
        outcome = verify
        expect(bisect_cmds).to be_empty
        expect(outcome.bisect).to be_nil
        expect(present?(job_file("bisect.json"))).to be(false)
      end
    end

    {
      "a fix bisect" => { "find" => "fix" },
      "another first commit" => { "first" => "e5" * 20 },
      "an old end that is not a sha" => { "old" => "HEAD~5" },
      "a new end that is an option" => { "new" => "--help" },
      "a version that starts with a dash" => { "version" => "-h" },
      "a bad flavor" => { "flavor" => "asan" }
    }.each do |what, change|
      it "does not rerun #{what} and deletes the agent's file" do
        File.write(job_file("bisect.json"), JSON.generate(agent_bisect.merge(change)))
        outcome = verify
        expect(bisect_cmds).to be_empty
        expect(outcome.bisect).to be_nil
        expect(present?(job_file("bisect.json"))).to be(false)
      end
    end

    it "reruns the bisect with the saved arguments after an aborted call" do
      box.on("bisect") do |kw|
        bisect_cmds << kw[:cmd]
        ran(nil, aborted: true)
      end
      expect(verify.bisect).to be_nil
      expect(present?(job_file("bisect.json"))).to be(false)
      box.on("bisect") do |kw|
        bisect_cmds << kw[:cmd]
        File.write(job_file("bisect.json"), JSON.generate(fresh_bisect))
        ran
      end
      expect(verify.bisect).to include("first" => sha_c)
      expect(bisect_cmds.size).to eq(2)
      expect(bisect_cmds.uniq.size).to eq(1)
    end

    it "does not rerun when introduced_by has a sha shorter than 8" do
      result["introduced_by"] = { "sha" => sha_c[0, 7], "version" => "17", "evidence" => "" }
      expect(verify.bisect).to be_nil
      expect(bisect_cmds).to be_empty
    end

    it "does not accept a bisect.json the test planted during the matrix when the step writes nothing" do
      box.on("matrix") do
        File.write(job_file("bisect.json"), JSON.generate(fresh_bisect))
        ran(write_matrix(cells))
      end
      box.on("bisect") { ran }
      outcome = verify
      expect(outcome.bisect).to be_nil
      expect(present?(job_file("bisect.json"))).to be(false)
      expect(present?(verified_file("bisect.json"))).to be(false)
    end

    context "with a fix found too" do
      let(:fix) { { "status" => "found", "commits" => [ { "sha" => sha_a, "version" => "17" } ], "evidence" => "" } }

      it "keeps the measured points when the bisect step rewrites the job's points.json to proven" do
        measured = points_body(parent: "pass", at: "pass")
        box.on("points") do
          File.write(job_file("points.json"), measured)
          ran(1)
        end
        box.on("bisect") do
          File.write(job_file("points.json"), points_body(parent: "fail", at: "pass"))
          File.write(job_file("bisect.json"), JSON.generate(fresh_bisect))
          ran
        end
        outcome = verify
        expect(outcome.points).to include("proven" => false)
        expect(File.read(verified_file("points.json"))).to eq(measured)
        expect(File.read(uploaded(outcome)["points.json"])).to eq(measured)
        expect(described_class.feedback(outcome)).to include("not proven")
      end
    end
  end

  describe "#unchanged?" do
    let(:measured) { [] }

    before do
      write_own_test
      box.on("matrix") do
        code = write_matrix(cells)
        measured << File.read(job_file("matrix.json"))
        ran(code)
      end
      verify
    end

    it "records the verified files and is true right after the call" do
      expect(JSON.parse(File.read(paths.verified))).to eq(
        "test.json" => sha256(manifest_json), "test.patch" => sha256(patch_text), "debug.patch" => nil,
        "matrix.json" => sha256(measured.first), "points.json" => nil, "bisect.json" => nil,
        "test/" => described_class::SafeDir.new(job).tree_digest("test")
      )
      expect(verifier.unchanged?(paths)).to be(true)
    end

    it "is false after test.patch changed" do
      File.write(job_file("test.patch"), "#{patch_text}more\n")
      expect(verifier.unchanged?(paths)).to be(false)
    end

    it "is false after test/test.json changed" do
      File.write(File.join(job, "test", "test.json"), manifest_json(expected.merge("19/debug" => "fail")))
      expect(verifier.unchanged?(paths)).to be(false)
    end

    it "is false after a debug.patch appeared" do
      File.write(job_file("debug.patch"), "late\n")
      expect(verifier.unchanged?(paths)).to be(false)
    end

    it "is false after test.patch was replaced by a symlink to an identical file" do
      copy = File.join(tmp, "copy.patch")
      File.write(copy, patch_text)
      File.unlink(job_file("test.patch"))
      File.symlink(copy, job_file("test.patch"))
      expect(verifier.unchanged?(paths)).to be(false)
    end

    it "is false after test/ was replaced by a symlink to an identical copy" do
      copy = File.join(tmp, "copy")
      FileUtils.cp_r(File.join(job, "test"), copy)
      FileUtils.rm_rf(File.join(job, "test"))
      File.symlink(copy, File.join(job, "test"))
      expect(verifier.unchanged?(paths)).to be(false)
    end

    it "is false without verified.json" do
      File.unlink(paths.verified)
      expect(verifier.unchanged?(paths)).to be(false)
    end
  end

  describe "#test_unchanged?" do
    def test_file(rel) = File.join(job, "test", rel)

    context "after an own test was verified" do
      before do
        write_own_test
        FileUtils.mkdir_p(test_file("sql"))
        File.write(test_file("sql/x.sql"), "select 1;\n")
        verify
      end

      it "is true right after the call" do
        expect(JSON.parse(File.read(paths.verified))["test/"]).to match(/\A[0-9a-f]{64}\z/)
        expect(verifier.test_unchanged?(paths)).to be(true)
      end

      it "is false after an edit under test/" do
        File.write(test_file("sql/x.sql"), "select 2;\n")
        expect(verifier.test_unchanged?(paths)).to be(false)
      end

      it "is false after a file was added under test/" do
        File.write(test_file("sql/y.sql"), "")
        expect(verifier.test_unchanged?(paths)).to be(false)
      end

      it "is false after a file was removed from test/" do
        File.delete(test_file("sql/x.sql"))
        expect(verifier.test_unchanged?(paths)).to be(false)
      end

      it "is false after a directory was added under test/" do
        Dir.mkdir(test_file("data"))
        expect(verifier.test_unchanged?(paths)).to be(false)
      end

      it "is false after a file was replaced by a symlink to identical content" do
        copy = File.join(tmp, "x.sql")
        FileUtils.cp(test_file("sql/x.sql"), copy)
        File.delete(test_file("sql/x.sql"))
        File.symlink(copy, test_file("sql/x.sql"))
        expect(verifier.test_unchanged?(paths)).to be(false)
      end

      it "is false after a directory was replaced by a symlink to an identical copy" do
        copy = File.join(tmp, "sql-copy")
        FileUtils.cp_r(test_file("sql"), copy)
        FileUtils.rm_rf(test_file("sql"))
        File.symlink(copy, test_file("sql"))
        expect(verifier.test_unchanged?(paths)).to be(false)
      end

      it "ignores a mode-only change: the test runs the same, pgt reads the files and never executes them" do
        File.chmod(0o755, test_file("t/001_bug.pl"))
        expect(verifier.test_unchanged?(paths)).to be(true)
      end

      it "is false when one of the verified files changed" do
        File.write(job_file("test.patch"), "#{patch_text}more\n")
        expect(verifier.test_unchanged?(paths)).to be(false)
      end

      it "is false without verified.json" do
        File.unlink(paths.verified)
        expect(verifier.test_unchanged?(paths)).to be(false)
      end
    end

    it "is false without a verified test" do
      verify(result.merge("test" => nil))
      expect(verifier.test_unchanged?(paths)).to be(false)
    end

    it "takes the tree of a reused test as the verifier wrote it" do
      stored = { "test.json" => manifest_json, "test.patch" => patch_text }
      FileUtils.mkdir_p(File.join(tmp, "stage", "candidates", "42"))
      stored.each { |name, body| File.write(File.join(tmp, "stage", "candidates", "42", name), body) }
      system("tar", "-czf", paths.bundle, "-C", File.join(tmp, "stage"), ".", exception: true)
      verify(result.merge("test" => { "reused_from" => 42 }))
      expect(verifier.test_unchanged?(paths)).to be(true)
      File.write(test_file("extra.sql"), "")
      expect(verifier.test_unchanged?(paths)).to be(false)
    end

    it "is false for a tree over the entry limit, even when nothing changed" do
      write_own_test
      FileUtils.mkdir_p(test_file("many"))
      described_class::TREE_ENTRIES.times { |i| File.write(test_file("many/#{i}.sql"), "") }
      verify
      expect(JSON.parse(File.read(paths.verified))["test/"]).to start_with("too large ")
      expect(verifier.test_unchanged?(paths)).to be(false)
    end

    it "is false for a tree over the byte limit" do
      write_own_test
      File.open(test_file("big.dat"), "w") { |f| f.truncate(described_class::TREE_BYTES + 1) }
      verify
      expect(JSON.parse(File.read(paths.verified))["test/"]).to start_with("too large ")
      expect(verifier.test_unchanged?(paths)).to be(false)
    end
  end

  describe "the cell logs" do
    let(:cells) do
      { "17/debug" => cell("fail", signature: signature).merge("log" => "logs/17-debug.txt"),
        "18/debug" => cell("fail", signature: signature).merge("log" => "logs/18-debug.txt"),
        "19/debug" => cell("pass").merge("log" => "logs/19-debug.txt"),
        "13/debug" => cell("n/a", reason: "feature added in 14").merge("log" => "../../etc/passwd") }
    end
    let(:logs) { %w[17 18 19].to_h { |v| [ "logs/#{v}-debug.txt", "matrix run #{v}\n" ] } }

    before do
      write_own_test
      FileUtils.mkdir_p(job_file("logs"))
      box.on("matrix") do
        logs.each { |name, body| File.binwrite(job_file(name), body) }
        ran(write_matrix(cells))
      end
    end

    def uploaded_logs(outcome)
      uploaded(outcome).select { |name, _| logs.key?(name) }.transform_values { |path| File.read(path) }
    end

    it "uploads the logs of the verification run although the job dir's logs were rewritten after it" do
      outcome = verify
      logs.each_key { |name| File.write(job_file(name), "a later run\n") }
      expect(uploaded_logs(outcome)).to eq(logs)
      expect(Dir.children(verified_file("logs")).sort).to eq(%w[17-debug.txt 18-debug.txt 19-debug.txt])
    end

    it "keeps the logs of the matrix run when a proof step rewrites them" do
      result["fix"] = { "status" => "found", "commits" => [ { "sha" => sha_a, "version" => "17" } ], "evidence" => "" }
      box.on("points") do
        logs.each_key { |name| File.write(job_file(name), "points run\n") }
        File.write(job_file("points.json"), points_body(parent: "fail", at: "pass"))
        ran
      end
      outcome = verify
      expect(outcome.points).to include("proven" => true)
      expect(uploaded_logs(outcome)).to eq(logs)
    end

    it "keeps the last MAX_LOG_BYTES of a large log, all the server keeps" do
      expect(described_class::LOG_BYTES).to eq(Triage::Ingestor::MAX_LOG_BYTES)
      big = Random.new(2).bytes(described_class::LOG_BYTES + 1000)
      logs["logs/17-debug.txt"] = big
      verify
      kept = File.binread(verified_file("logs/17-debug.txt"))
      expect(kept.bytesize).to eq(described_class::LOG_BYTES)
      expect(Digest::SHA256.hexdigest(kept)).to eq(Digest::SHA256.hexdigest(big.byteslice(-described_class::LOG_BYTES, described_class::LOG_BYTES)))
    end

    it "skips a missing log and one that is not a regular file" do
      box.on("matrix") do
        File.write(job_file("logs/17-debug.txt"), "matrix run 17\n")
        File.symlink(job_file("logs/17-debug.txt"), job_file("logs/18-debug.txt"))
        ran(write_matrix(cells))
      end
      verify
      expect(Dir.children(verified_file("logs"))).to eq(%w[17-debug.txt])
    end
  end

  describe ".feedback" do
    before { write_own_test }

    it "names each cell and each mismatching target with declared and actual outcome" do
      cells["18/debug"] = cell("pass")
      cells["master/debug"] = cell("fail", signature: signature)
      text = described_class.feedback(verify)
      expect(text).to include("17/debug: declared fail, measured fail")
      expect(text).to include("13/debug: declared n/a, measured n/a; reason feature added in 14")
      expect(text.scan("18/debug: declared fail, measured pass").size).to eq(2)
      expect(text).to include("master/debug: declared unknown, measured fail; signature {\"checks\":[\"bug\"]")
      expect(text).to include("master/debug: measured fail")
      expect(text).to include("test/")
      expect(text).to end_with("#{described_class::MISMATCH_ADVICE}\n#{described_class::FINAL}")
      expect(text).not_to include("keep the test")
    end

    it "tells an own test with only undeclared targets that it needs no edit" do
      cells["master/debug"] = cell("fail", signature: signature)
      outcome = verify
      expect(outcome.status).to eq(:unknown)
      text = described_class.feedback(outcome)
      expect(text).to end_with("#{described_class::UNDECLARED_ADVICE}\n#{described_class::FINAL}")
      expect(text).to include("No target was declared wrongly. You do not need to edit the test.")
    end

    it "tells a reused test that it stays as it is" do
      cells["18/debug"] = cell("pass")
      outcome = described_class::Outcome.new(
        status: :unknown, message: "the reused test's stored outcomes differ", matrix: { "cells" => cells },
        mismatches: [ { "target" => "18/debug", "declared" => "fail", "actual" => "pass" } ], unknown: [], points: nil, bisect: nil
      )
      text = described_class.feedback(outcome, reused: true)
      expect(text).to end_with("#{described_class::REUSED_ADVICE}\n#{described_class::FINAL}")
      expect(text).to include("This is another thread's test and it stays as it is; your copies are not used.")
      expect(text).not_to include(described_class::MISMATCH_ADVICE)
    end

    it "asks to fix an invalid test after its message" do
      outcome = described_class::Outcome.new(status: :invalid, message: "test/test.json is missing", matrix: nil,
                                             mismatches: [], unknown: [], points: nil, bisect: nil)
      text = described_class.feedback(outcome, reused: true)
      expect(text).to eq("Verification: invalid.\nProblem:\ntest/test.json is missing\nFix this and answer again.\n" \
                         "#{described_class::FINAL}")
    end

    it "carries the message of an invalid test" do
      box.on("pack") do |kw|
        File.write(kw[:err], "patch touches src/backend/x.c outside the test module\n")
        ran(2)
      end
      text = described_class.feedback(verify)
      expect(text).to include("src/backend/x.c outside the test module")
    end

    it "reports the proof steps" do
      points = { "version" => "17", "flavor" => "debug", "commit" => sha_a, "parent" => sha_b, "commit_outcome" => "pass",
                 "parent_outcome" => "fail", "proven" => true }
      outcome = described_class::Outcome.new(status: :unknown, matrix: { "cells" => {} }, mismatches: [], unknown: [],
                                             points: points, bisect: nil)
      text = described_class.feedback(outcome)
      expect(text).to include(sha_a, "parent #{sha_b} fail", "proven")
      expect(text).to match(/bisect.*dropped/i)
    end

    it "stays within 12000 ASCII characters with 200 cells of long signatures, and fast" do
      long = { "checks" => [ "bug" ], "crash" => "é" * 3000, "diff_sha" => "x", "excerpt" => "line\n" * 3000 }
      many = (1..200).to_h { |i| [ "v#{i}/debug", cell(i.even? ? "pass" : "fail", signature: long, reason: "ré" * 500) ] }
      outcome = described_class::Outcome.new(
        status: :mismatch, message: "é" * 5000, matrix: { "module" => "m", "cells" => many, "mismatches" => [] },
        mismatches: many.keys.map { |t| { "target" => t, "declared" => "fail", "actual" => "passé" * 100 } },
        unknown: many.keys, points: nil, bisect: nil
      )
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      text = described_class.feedback(outcome)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1.0
      expect(text.size).to be <= 12_000
      expect(text).to be_ascii_only
      expect(text).to include("more", "complete result object")
      expect(text.lines.map(&:size).max).to be < 400
    end

    it "cuts a long invalid message to ASCII and does not raise on odd signatures" do
      odd = { "x" => { "outcome" => "fail", "signature" => { "n" => Float::NAN }, "reason" => nil } }
      outcome = described_class::Outcome.new(status: :invalid, message: "é\u0000" * 5000, matrix: { "cells" => odd },
                                             mismatches: [], unknown: [], points: nil, bisect: nil)
      text = described_class.feedback(outcome)
      expect(text).to be_ascii_only
      expect(text).not_to include("\u0000")
      expect(text.lines.map(&:size).max).to be <= 2001
      expect(text).to include("x: declared fail, measured fail; signature")
    end

    it "lists the conflicts with the measured table before the advice" do
      outcome = described_class::Outcome.new(status: :ok, matrix: { "cells" => { "17/debug" => cell("fail") } },
                                             mismatches: [], unknown: [], points: nil, bisect: nil)
      text = described_class.feedback(outcome, conflicts: [ "17 fails in the matrix but is not in affected_versions" ])
      expect(text).to start_with("Verification: ok.")
      expect(text).to end_with("#{described_class::CONFLICTS}\n- 17 fails in the matrix but is not in affected_versions\n" \
                               "#{described_class::UNDECLARED_ADVICE}\n#{described_class::FINAL}")
    end
  end

  describe ".conflicts" do
    def measured(outcomes)
      cells = outcomes.transform_values { |o| cell(o) }
      described_class::Outcome.new(status: :ok, matrix: { "cells" => cells }, mismatches: [], unknown: [], points: nil, bisect: nil)
    end

    def result(verdict: "confirmed_bug", affected: [])
      { "verdict" => verdict, "affected_versions" => affected }
    end

    let(:table) do
      measured("15/debug" => "pass", "15/release" => "pass", "17/debug" => "fail", "17/release" => "pass",
               "18/debug" => "broken", "18/release" => "skip", "master/debug" => "n/a", "master/release" => "n/a")
    end

    it "is empty when the result matches the table" do
      expect(described_class.conflicts(result(affected: %w[17]), table)).to eq([])
    end

    it "is empty without a matrix" do
      none = described_class::Outcome.new(status: :none, matrix: nil, mismatches: [], unknown: [], points: nil, bisect: nil)
      expect(described_class.conflicts(result(affected: %w[15]), none)).to eq([])
      expect(described_class.conflicts(result(affected: %w[15]), measured({}))).to eq([])
    end

    it "wants every version with a failing cell in affected_versions" do
      expect(described_class.conflicts(result, table)).to eq([ "17 fails in the matrix but is not in affected_versions" ])
    end

    it "wants a failing cell for a listed version that ran" do
      expect(described_class.conflicts(result(affected: %w[15 17]), table))
        .to eq([ "15 is in affected_versions but none of its cells fails" ])
    end

    it "allows a listed version whose cells are all n/a, skip or broken" do
      expect(described_class.conflicts(result(affected: %w[17 18 master]), table)).to eq([])
    end

    it "does not allow a listed version with a pass next to a broken cell" do
      mixed = measured("17/debug" => "fail", "16/debug" => "pass", "16/release" => "broken")
      expect(described_class.conflicts(result(affected: %w[16 17]), mixed))
        .to eq([ "16 is in affected_versions but none of its cells fails" ])
    end

    it "allows a listed version the matrix did not run" do
      expect(described_class.conflicts(result(affected: %w[14 17]), table)).to eq([])
    end

    it "refuses already_fixed with a failing cell" do
      expect(described_class.conflicts(result(verdict: "already_fixed", affected: %w[17]), table))
        .to eq([ "verdict already_fixed, but 17 fails: fixed on some branches only is confirmed_bug" ])
      expect(described_class.conflicts(result(verdict: "already_fixed"), measured("17/debug" => "pass"))).to eq([])
    end
  end
end
