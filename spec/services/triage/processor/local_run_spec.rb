require "rails_helper"
require "tmpdir"
require "stringio"

RSpec.describe Triage::Processor::LocalRun do
  FakeLocalWiring = Struct.new(:root, :client, :runner, :job_factory, :sandbox_check)

  class FakeLocalClient
    attr_reader :submitted
    attr_accessor :error

    def initialize
      @submitted = []
    end

    def preview_bundle(_topic_id, to:)
      raise error if error

      File.write(to, "tar")
      to
    end

    def submit_result(*args, **) = @submitted << args
  end

  class FakeLocalRunner
    attr_accessor :error
    attr_writer :name

    def name = @name || "agy"

    def prepare_home!
      raise error if error
    end
  end

  FakeLocalJob = Struct.new(:report, :paths) do
    def run(_tar)
      FileUtils.touch(paths.parked) if paths && report.kind == :upload
      report
    end

    def uploaded!(*) = raise("a local run uploads nothing")
    def park_upload!(*) = raise("a local run uploads nothing")
  end

  let(:root) do
    Dir.mktmpdir("local").tap do |dir|
      FileUtils.mkdir_p([ File.join(dir, "repo.git"), File.join(dir, "inst") ])
      File.write(File.join(dir, "inst", "builds.json"), "{}")
    end
  end
  let(:client) { FakeLocalClient.new }
  let(:runner) { FakeLocalRunner.new }
  let(:out) { StringIO.new }
  let(:fields) do
    { model: "claude-opus-5-5-medium", effort: "medium", duration_s: 120.4, input_tokens: 10, cached_input_tokens: 5,
      output_tokens: 3 }
  end
  let(:report) { Triage::Processor::Job::Report.new(kind: :upload, fields:, result_path: result_path, files:) }
  let(:result_path) { nil }
  let(:files) { {} }
  let(:jobs) { [] }
  let(:wiring) do
    FakeLocalWiring.new(root, client, runner, lambda do |paths:, claim:|
      jobs << [ paths, claim ]
      FakeLocalJob.new(report, paths)
    end)
  end

  after { FileUtils.rm_rf(root) }

  def call(topic_id: 42)
    described_class.new(wiring:, topic_id:, out:, clock: -> { Time.at(1_700_000_000) }).call
  end

  def paths = Triage::Processor::Paths.new(root:, topic_id: 42, run_id: "local-1700000000")

  def write(name, body)
    path = File.join(root, name)
    File.write(path, body.is_a?(String) ? body : JSON.generate(body))
    path
  end

  describe "a result" do
    let(:summary_text) { "The server crashes." }
    let(:result) { triage_result("summary" => summary_text) }
    let(:result_path) { write("result.json", result) }
    let(:files) do
      {
        "test.json" => write("test.json", "expected" => { "17/debug" => "fail", "15/debug" => "pass" }),
        "matrix.json" => write("matrix.json", triage_matrix("15/debug" => "pass", "17/debug" => "fail")),
        "points.json" => write("points.json", "commit" => "a" * 40, "parent_outcome" => "pass", "commit_outcome" => "fail",
                                              "proven" => true)
      }
    end

    it "exits 0, uploads nothing and runs the job with a local run id" do
      expect(call).to eq(0)
      expect(client.submitted).to be_empty
      expect([ paths.job_dir, paths.ctl_dir ].map { |d| File.directory?(d) }).to eq([ true, true ])
      expect(File.exist?(paths.parked)).to be(false)
      claim = jobs.first[1]
      expect([ claim.topic_id, claim.run_id, claim.mode, claim.prompt_version ]).to eq([ 42, "local-1700000000", "first", "local" ])
    end

    it "writes summary.json" do
      call
      summary = JSON.parse(File.read(File.join(paths.ctl_dir, "summary.json")))
      expect(summary).to eq(
        "topic_id" => 42, "run_id" => "local-1700000000", "model" => "claude-opus-5-5-medium", "effort" => "medium",
        "duration_s" => 120.4, "input_tokens" => 10, "cached_input_tokens" => 5, "output_tokens" => 3,
        "verdict" => "confirmed_bug", "repro_status" => "reproduced", "impact_level" => "high", "test" => "own",
        "fix_status" => "none_found", "files" => %w[test.json matrix.json points.json],
        "job_dir" => paths.job_dir, "ctl_dir" => paths.ctl_dir
      )
    end

    it "prints the summary lines" do
      call
      expect(out.string).to include("verdict: confirmed_bug", "repro: reproduced", "impact: crash / ordinary / high",
                                    "hardening: no  regression: no  security: no", "test: own", "fix: none_found",
                                    "introduced by: -", "tokens: 10 in, 5 cached, 3 out; 120 s", "The server crashes.",
                                    "job dir: #{paths.job_dir}", "ctl dir: #{paths.ctl_dir}")
    end

    it "prints one line per matrix cell with the declared outcome" do
      call
      lines = out.string.lines.map(&:strip)
      expect(lines).to include("17/debug       fail     declared fail", "15/debug       pass     declared pass")
    end

    it "prints the proof line" do
      call
      expect(out.string).to include("proof: commit #{"a" * 12}, parent pass, commit fail, proven true")
    end

    it "prints a reused test and a missing impact" do
      result.merge!("test" => { "reused_from" => 9 }, "impact" => nil, "fix" => { "status" => "found", "evidence" => "",
                    "commits" => [ { "sha" => "b" * 40, "version" => "17" } ] })
      call
      expect(out.string).to include("test: reused from 9", "impact: -", "fix: found: #{"b" * 12} (17)")
    end

    context "with escape sequences in the summary" do
      let(:summary_text) { "ok\e]0;owned\a\e[31mred\e[0m #{"x" * 700}" }

      it "prints it clean and cut" do
        call
        expect(out.string).not_to match(/[\e\a]/)
        expect(out.string.lines.map(&:chomp).map(&:length).max).to be <= 303
        expect(out.string).to include("ok?]0;owned??[31mred")
      end
    end
  end

  describe "a bad result or bad files" do
    it "survives a missing result file" do
      wiring.job_factory = lambda do |paths:, claim:|
        FakeLocalJob.new(Triage::Processor::Job::Report.new(kind: :upload, fields:, result_path: File.join(root, "none.json"), files: {}))
      end
      expect(call).to eq(1)
      expect(out.string).to include("could not read the result:", "ctl dir: #{paths.ctl_dir}")
      expect(File.directory?(paths.ctl_dir)).to be(true)
    end

    context "with a result file that is an array" do
      let(:result_path) { write("result.json", "[]") }

      it "reports it" do
        expect(call).to eq(1)
        expect(out.string).to include("could not read the result: not a JSON object")
      end
    end

    context "with malformed matrix.json and test.json" do
      let(:result_path) { write("result.json", triage_result) }
      let(:files) { { "matrix.json" => write("matrix.json", "{nope"), "test.json" => write("test.json", "[1]") } }

      it "prints the summary without the matrix" do
        expect(call).to eq(0)
        expect(out.string).to include("verdict: confirmed_bug")
        expect(out.string).not_to include("declared")
      end
    end

    context "with null repro, impact and test" do
      let(:result_path) { write("result.json", triage_result("verdict" => "multi_report", "repro" => nil, "impact" => nil, "test" => nil)) }

      it "prints dashes and test none" do
        expect(call).to eq(0)
        expect(out.string).to include("verdict: multi_report", "repro: -", "impact: -", "test: none")
        expect(JSON.parse(File.read(File.join(paths.ctl_dir, "summary.json")))).to include("test" => "none", "repro_status" => nil)
      end
    end

    context "with many summary lines" do
      let(:result_path) { write("result.json", triage_result("summary" => (1..30).map { |i| "row#{i}" }.join("\n"))) }

      it "prints at most 12 of them" do
        call
        expect(out.string).to include("row12\n")
        expect(out.string).not_to include("row13")
      end
    end
  end

  describe "a failure" do
    let(:fields) { super().merge(failure_kind: "agent", error_message: (1..30).map { |i| "line #{i}" }.join("\n")) }

    it "prints the kind and the first 20 lines of the message and exits 1" do
      expect(call).to eq(1)
      expect(out.string).to include("failed: agent", "line 1\n", "line 20\n", "job dir:")
      expect(out.string).not_to include("line 21")
      expect(File.exist?(File.join(paths.ctl_dir, "summary.json"))).to be(false)
    end
  end

  describe "a failure message with control characters" do
    let(:fields) { super().merge(failure_kind: "agent", error_message: "bad\e[2Jnews\u202Eevil\u200Bx") }

    it "prints it clean" do
      call
      expect(out.string).not_to match(/[\e\u202E\u200B]/)
      expect(out.string).to include("bad?[2Jnews?evil?x")
    end
  end

  describe "parked and stopped" do
    it "says the job stays and exits 2 for parked" do
      wiring.job_factory = ->(paths:, claim:) { FakeLocalJob.new(Triage::Processor::Job::Report.new(kind: :parked, reason: "usage limit")) }
      expect(call).to eq(2)
      expect(out.string).to include("the run was interrupted (usage limit) and dropped: a local run can not be resumed")
      expect([ paths.job_dir, paths.ctl_dir ].map { |d| File.exist?(d) }).to eq([ false, false ])
    end

    it "exits 2 for stopped" do
      wiring.job_factory = ->(paths:, claim:) { FakeLocalJob.new(Triage::Processor::Job::Report.new(kind: :stopped, reason: "auth: login")) }
      expect(call).to eq(2)
      expect(out.string).to include("interrupted (auth: login) and dropped")
      expect([ paths.job_dir, paths.ctl_dir ].map { |d| File.exist?(d) }).to eq([ false, false ])
    end
  end

  describe "problems before the job" do
    it "reports an unknown thread and removes the directories" do
      client.error = Lineage::Processor::Client::Conflict.new("404")
      expect(call).to eq(1)
      expect(out.string).to include("thread 42 not found or not active")
      expect([ paths.job_dir, paths.ctl_dir ].map { |d| File.exist?(d) }).to eq([ false, false ])
      expect(jobs).to be_empty
    end

    it "reports a client error and removes the directories" do
      client.error = Lineage::Processor::Client::Error.new("500: boom")
      expect(call).to eq(1)
      expect(out.string).to include("500: boom")
      expect([ paths.job_dir, paths.ctl_dir ].map { |d| File.exist?(d) }).to eq([ false, false ])
    end

    it "prints the message of a missing login" do
      runner.error = Triage::Processor::AgyHome::NoLogin.new("agy login missing, run: task triage-login")
      expect(call).to eq(1)
      expect(out.string).to include("run: task triage-login")
      expect(jobs).to be_empty
    end

    it "prints the message of any runner's missing login" do
      runner.error = Triage::Processor::NoLogin.new("login missing, run: task triage-login")
      expect(call).to eq(1)
      expect(out.string).to include("login missing, run: task triage-login")
      expect(jobs).to be_empty
    end

    %w[repo.git inst/builds.json].each do |part|
      it "refuses a box without #{part} before the download" do
        FileUtils.rm_rf(File.join(root, part))
        expect(call).to eq(1)
        expect(out.string).to include("the triage box is not built: run task triage-refresh")
        expect(jobs).to be_empty
        expect(Dir.exist?(File.join(root, "jobs"))).to be(false)
      end
    end

    describe "the sandbox check" do
      let(:wanted) { Triage::Processor::SandboxCheck::WANTED }

      def checked(facts, answer = "")
        Triage::Processor::SandboxCheck::Result.new(facts:, answer:, denied: 1, stderr: "")
      end

      it "prints the failing lines and exits 1 before the download" do
        wiring.sandbox_check = -> { checked(wanted.merge("token" => "visible", "bypass" => "allowed"), "it ran") }
        expect(call).to eq(1)
        expect(out.string).to include("agy's sandbox does not hold:\ntoken=visible\nbypass=allowed\nit ran\n" \
                                      "run task triage-sandboxtest")
        expect(jobs).to be_empty
        expect(Dir.exist?(File.join(root, "jobs"))).to be(false)
      end

      it "names the runner whose sandbox does not hold" do
        runner.name = "codex"
        facts = Triage::Processor::CodexSandboxCheck::WANTED.merge("socket" => "visible")
        wiring.sandbox_check = lambda do
          Triage::Processor::CodexSandboxCheck::Result.new(facts:, answer: "", denied: 0, stderr: "")
        end
        expect(call).to eq(1)
        expect(out.string).to include("codex's sandbox does not hold:\nsocket=visible\nrun task triage-sandboxtest")
        expect(jobs).to be_empty
      end

      it "goes on when the sandbox holds" do
        wiring.sandbox_check = -> { checked(wanted.dup) }
        call
        expect(jobs.size).to eq(1)
        expect(out.string).not_to include("does not hold")
      end
    end

    it "refuses while the box lock is held" do
      File.open(File.join(root, "lock"), File::RDWR | File::CREAT) do |f|
        f.flock(File::LOCK_EX)
        expect(call).to eq(1)
      end
      expect(out.string).to include("another triage job holds")
    end
  end
end
