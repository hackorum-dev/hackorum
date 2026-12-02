require "rails_helper"
require "tmpdir"

RSpec.describe Triage::Processor::Job, "with the claude runner" do
  let(:tmp) { Dir.mktmpdir("job-claude") }
  let(:root) { File.join(tmp, "root") }
  let(:paths) { Triage::Processor::Paths.new(root: root, topic_id: 7, run_id: 42) }
  let(:claim) { Lineage::Processor::Client::Claim.new(run_id: 42, topic_id: 7, mode: "fresh", prompt_version: "p1") }
  let(:overrides) { {} }
  let(:config) do
    base = Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, runner: "claude")
    values = Triage::Processor::Config::CHECKS.keys.reject { |k| k == :model }.to_h { |k| [ k, base.public_send(k) ] }
    Triage::Processor::Config.new(values.merge(turn_timeout_s: 3600, retry_turns: 1, retry_timeout_s: 1200,
                                               limit_retry_s: 900, on_limit: "stop").merge(overrides))
  end
  let(:stop) { Lineage::Processor::StopFlag.new }
  let(:said) { [] }
  let(:fixtures) { Rails.root.join("spec/fixtures/triage/claude") }
  let(:session) { "b31662a1-2450-4fb3-a1f7-e33e0940efa2" }
  let(:refresh) { "sk-ant-ort01-#{'r3fr3sh' * 6}" }
  let(:claude_home) { Triage::Processor::ClaudeHome.new(root:) }
  let(:schema) { JSON.parse(Rails.root.join("config/triage/result.schema.json").read) }
  let(:unpacker) { Triage::Processor::Unpacker.new }

  let(:box) do
    Class.new do
      attr_reader :calls
      attr_accessor :turns

      def initialize
        @calls = []
        @turns = []
      end

      def abort! = nil

      def run(**args)
        @calls << args
        turn = @turns.shift or raise "unexpected box run"
        File.binwrite(args[:out], turn.respond_to?(:call) ? turn.call(args) : turn)
        File.write(args[:err], "")
        Triage::Processor::ContainerRun::Result.new(exit_code: 0, timed_out: false, aborted: false, duration_s: 2.5)
      end
    end.new
  end

  let(:runner) { Triage::ClaudeRunner.new(config:, agy_box: box, claude_home:) }

  let(:completer) do
    Class.new do
      def call(paths) = FileUtils.mkdir_p(File.join(paths.job_dir, "branches.git", "objects"))
    end.new
  end

  let(:verifier) do
    Class.new do
      attr_reader :calls
      attr_accessor :outcomes

      def initialize
        @calls = []
        @outcomes = []
      end

      def call(paths, result)
        @calls << result
        @seen = manifest(paths)
        @seen_tree = tree(paths)
        @outcomes.shift or raise "unexpected verification"
      end

      def unchanged?(paths) = manifest(paths) == @seen
      def test_unchanged?(paths) = tree(paths) == @seen_tree

      private

      def manifest(paths)
        File.read(File.join(paths.job_dir, "test", "test.json"))
      rescue SystemCallError
        nil
      end

      def tree(paths)
        dir = File.join(paths.job_dir, "test")
        Dir.glob("**/*", base: dir).sort.map do |rel|
          path = File.join(dir, rel)
          [ rel, File.file?(path) ? File.read(path) : :dir ]
        end
      end
    end.new
  end

  let(:uploads) do
    Class.new do
      attr_reader :calls

      def initialize = @calls = []

      def collect(paths, result, outcome, last_turn:)
        @calls << { result:, outcome:, last_turn: }
        { "logs/agent-stderr.txt" => paths.stderr(last_turn) }
      end
    end.new
  end

  let(:quota) do
    Class.new do
      def read = {}
      def decide(_buckets, now:) = [ :go ]
    end.new
  end

  before do
    FileUtils.mkdir_p(claude_home.path)
    File.write(File.join(claude_home.path, ".credentials.json"),
               JSON.generate("claudeAiOauth" => { "accessToken" => "sk-ant-oat01-#{'acc3ss' * 6}", "refreshToken" => refresh }))
    @now = Time.utc(2026, 12, 1, 10)
  end

  after { FileUtils.rm_rf(tmp) }

  def job
    described_class.new(
      paths:, claim:, config:, runner:, completer:, verifier:, uploads:, home: claude_home, quota:, stop:,
      unpacker:, say: ->(line) { said << line }, sleeper: ->(seconds) { @now += seconds }, clock: -> { @now }
    )
  end

  def bundle
    src = File.join(tmp, "src")
    FileUtils.mkdir_p(File.join(src, "messages"))
    File.write(File.join(src, "README.md"), "read me")
    File.write(File.join(src, "result.schema.json"), JSON.generate(schema))
    tar = File.join(tmp, "bundle.tar.gz")
    system("tar", "-czf", tar, "-C", src, ".", exception: true)
    tar
  end

  def fixture(name) = File.binread(fixtures.join("#{name}.jsonl"))

  def answering(name, output: triage_result)
    fixture(name).lines.map do |line|
      data = JSON.parse(line)
      data["structured_output"] = output if data["structured_output"].is_a?(Hash)
      "#{JSON.generate(data)}\n"
    end.join
  end

  def event(type, **fields) = "#{JSON.generate({ type:, **fields })}\n"

  def outcome(status, message = nil)
    Triage::Processor::Verifier::Outcome.new(status:, message:, matrix: nil, mismatches: [], unknown: [], points: nil,
                                             bisect: nil)
  end

  def mismatch
    Triage::Processor::Verifier::Outcome.new(
      status: :mismatch, message: "declared outcomes differ", matrix: nil, bisect: nil, points: nil, unknown: [],
      mismatches: [ { "target" => "17/debug", "declared" => "fail", "actual" => "pass" } ]
    )
  end

  def write_test(dir, body)
    FileUtils.mkdir_p(File.join(dir, "test"))
    File.write(File.join(dir, "test", "test.json"), body)
  end

  def state = JSON.parse(File.read(paths.state))

  def argv(call) = call[:cmd]

  it "uploads the first turn's answer with the model, effort, usage and runner" do
    box.turns << answering("answer")
    verifier.outcomes << outcome(:ok)

    report = job.run(bundle)

    expect(report.kind).to eq(:upload)
    expect(report.fields).to include(
      exit_code: 0, model: "claude-opus-5-5", effort: "high",
      input_tokens: 24_510, cached_input_tokens: 11_856, output_tokens: 1325
    )
    expect(report.fields).not_to have_key(:failure_kind)
    expect(state).to include("runner" => "claude", "conversation_id" => session)
    expect(box.calls.size).to eq(1)
    expect(argv(box.calls.first)).to include("claude", "--model", "claude-opus-5-5")
    expect(argv(box.calls.first)).not_to include("--resume")
  end

  it "resumes the session in a correction turn and sums the usage of both turns" do
    box.turns << ->(args) { write_test(args[:job_dir], "v1") && answering("answer") }
    box.turns << ->(args) { write_test(args[:job_dir], "v2") && answering("resumed") }
    verifier.outcomes << mismatch << outcome(:ok)

    report = job.run(bundle)

    expect(report.kind).to eq(:upload)
    expect(report.fields).to include(exit_code: 0, input_tokens: 38_173, cached_input_tokens: 24_504, output_tokens: 1788)
    expect(box.calls.size).to eq(2)
    resume = argv(box.calls.last)
    expect(resume[resume.index("--resume") + 1]).to eq(session)
    expect(state).to include("turn" => 2, "retry_turns_used" => 1)
  end

  it "fails a refused first turn as refused after one box run, without parking" do
    box.turns << (event("system", subtype: "init", session_id: session) +
                  event("system", subtype: "model_refusal_no_fallback", api_refusal_explanation: "flagged"))

    report = job.run(bundle)

    expect(report.kind).to eq(:upload)
    expect(report.fields).to include(failure_kind: "refused", error_message: "flagged")
    expect(box.calls.size).to eq(1)
    expect(uploads.calls).to be_empty
    expect(state).to include("parks" => 0)
  end

  it "parks on a rate limit with on_limit stop" do
    message = { id: "msg_1", role: "assistant", content: [ { type: "text", text: "You've hit your limit" } ] }
    box.turns << (event("system", subtype: "init", session_id: session) +
                  event("assistant", message:, error: "rate_limit"))

    report = job.run(bundle)

    expect(report.kind).to eq(:parked)
    expect(File.file?(paths.parked)).to be true
    expect(box.calls.size).to eq(1)
    expect(uploads.calls).to be_empty
  end

  it "forgets the session transcript after the upload and keeps the login" do
    transcript = File.join(claude_home.path, "projects", "-job-dir", "#{session}.jsonl")
    box.turns << lambda do |_|
      FileUtils.mkdir_p(File.dirname(transcript))
      File.write(transcript, "{}\n")
      answering("answer")
    end
    verifier.outcomes << outcome(:ok)

    session_job = job
    expect(session_job.run(bundle).fields[:exit_code]).to eq(0)
    expect(File.exist?(transcript)).to be true

    session_job.uploaded!("done")

    expect(File.exist?(transcript)).to be false
    expect(File.file?(File.join(claude_home.path, ".credentials.json"))).to be true
  end

  it "withholds an answer that contains the refresh token as a leak" do
    box.turns << answering("answer", output: triage_result("summary" => "token #{refresh} here"))
    verifier.outcomes << outcome(:ok)

    report = job.run(bundle)

    expect(report.fields).to include(exit_code: 1, failure_kind: "leak", error_message: "token found in result.json")
    expect(report.fields.values.join).not_to include(refresh)
    expect(report.files).to eq({})
    expect(report.result_path).to be_nil
  end
end
