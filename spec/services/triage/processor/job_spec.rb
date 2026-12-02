require "rails_helper"
require "tmpdir"

RSpec.describe Triage::Processor::Job do
  let(:tmp) { Dir.mktmpdir("job") }
  let(:root) { File.join(tmp, "root") }
  let(:paths) { Triage::Processor::Paths.new(root: root, topic_id: 7, run_id: 42) }
  let(:claim) { Lineage::Processor::Client::Claim.new(run_id: 42, topic_id: 7, mode: "fresh", prompt_version: "p1") }
  let(:overrides) { {} }
  let(:config) do
    values = Triage::Processor::Config.load.then do |c|
      Triage::Processor::Config::CHECKS.keys.reject { |k| k == :model }.to_h { |k| [ k, c.public_send(k) ] }
    end
    Triage::Processor::Config.new(values.merge(turn_timeout_s: 3600, retry_turns: 1, retry_timeout_s: 1200,
                                               limit_retry_s: 900, on_limit: "wait").merge(overrides))
  end
  let(:stop) { Lineage::Processor::StopFlag.new }
  let(:said) { [] }
  let(:slept) { [] }
  let(:secret) { "ya29.#{'s3cr3t' * 6}" }
  let(:schema) { JSON.parse(Rails.root.join("config/triage/result.schema.json").read) }
  let(:good) { triage_result }
  let(:not_a_bug) { good.merge("verdict" => "likely_not_a_bug", "impact" => nil) }
  let(:bad) { { "verdict" => "maybe" } }
  let(:scratch) { %w[work verify pgdata custom branches.git tmp] }
  let(:crash) { Class.new(Exception) }

  let(:runner) do
    Class.new do
      attr_reader :calls, :steps
      attr_accessor :cumulative, :name, :refusal_ends

      def initialize
        @calls = []
        @steps = []
        @cumulative = true
        @name = "agy"
        @refusal_ends = true
      end

      def model = "claude-opus-5-5-high"
      def effort = "high"
      def cumulative_usage? = @cumulative
      def refusal_ends_turn? = @refusal_ends

      def call(paths, turn:, timeout:)
        step(paths, { kind: :call, turn:, timeout: })
      end

      def resume(paths, turn:, timeout:, conversation_id:, message:)
        step(paths, { kind: :resume, turn:, timeout:, conversation_id:, message: })
      end

      private

      def step(paths, call)
        @calls << call
        File.write(paths.stderr(call[:turn]), "stderr of turn #{call[:turn]}\n")
        result = @steps.shift or raise "unexpected turn #{call[:turn]}"
        result.respond_to?(:call) ? result.call(paths, call) : result
      end
    end.new
  end

  let(:completer) do
    Class.new do
      attr_reader :calls
      attr_accessor :error

      def initialize = @calls = 0

      def call(paths)
        @calls += 1
        raise @error if @error
        FileUtils.mkdir_p(File.join(paths.job_dir, "branches.git", "objects"))
        nil
      end
    end.new
  end

  let(:verifier) do
    Class.new do
      attr_reader :calls, :outcomes
      attr_accessor :unchanged, :unchanged_calls, :verified_patch

      def initialize
        @calls = []
        @outcomes = []
        @unchanged = nil
        @unchanged_calls = 0
        @verified_patch = "abc"
      end

      def call(paths, result)
        @calls << result
        @seen = manifest(paths)
        @seen_tree = tree(paths)
        outcome = @outcomes.shift or raise "unexpected verification"
        outcome.respond_to?(:call) ? outcome.call(paths, result) : outcome
      end

      def unchanged?(paths)
        @unchanged_calls += 1
        @unchanged.nil? ? manifest(paths) == @seen : @unchanged
      end

      def test_unchanged?(paths)
        !@verified_patch.nil? && (@unchanged.nil? ? tree(paths) == @seen_tree : @unchanged)
      end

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
      attr_accessor :extra

      def initialize
        @calls = []
        @extra = {}
      end

      def collect(paths, result, outcome, last_turn:)
        @calls << { result:, outcome:, last_turn: }
        patch = File.join(paths.job_dir, "test.patch")
        File.write(patch, "a test")
        { "test.patch" => patch, "logs/agent-stderr.txt" => paths.stderr(last_turn) }.merge(@extra)
      end
    end.new
  end

  let(:agy_home) do
    Class.new do
      attr_reader :built, :renewed, :forgotten
      attr_accessor :no_login, :no_secret, :forget_error

      def initialize(secret)
        @secret = secret
        @built = []
        @renewed = []
        @forgotten = []
      end

      def forget_conversation(id)
        raise @forget_error if @forget_error

        @forgotten << id
        []
      end

      def renew_job_token(dir)
        @renewed << dir
        true
      end

      def build_job_home(dir)
        raise Triage::Processor::AgyHome::NoLogin, "agy login token is missing, run: task triage-login" if @no_login
        @built << dir
        FileUtils.mkdir_p(File.join(dir, ".gemini"))
        dir
      end

      def secrets(dir = nil)
        return [] if @no_secret

        refreshed = dir && File.join(dir, "refreshed")
        refreshed && File.file?(refreshed) ? [ @secret, File.read(refreshed) ] : [ @secret ]
      end
    end.new(secret)
  end

  let(:quota) do
    Class.new do
      attr_reader :reads, :nows
      attr_accessor :verdict, :error

      def initialize
        @reads = 0
        @nows = []
        @verdict = [ :go ]
      end

      def read
        @reads += 1
        raise @error if @error
        { "3p-5h" => :bucket }
      end

      def decide(_buckets, now:)
        @nows << now
        @verdict
      end
    end.new
  end

  let(:unpacker) { Triage::Processor::Unpacker.new }

  before { @now = Time.utc(2026, 12, 1, 10) }

  after { FileUtils.rm_rf(tmp) }

  def job(on = paths, by = claim, stop_flag: stop)
    described_class.new(
      paths: on, claim: by, config: config, runner: runner, completer: completer, verifier: verifier, uploads: uploads,
      home: agy_home, quota: quota, stop: stop_flag, unpacker: unpacker, say: ->(line) { said << line },
      sleeper: lambda do |seconds|
        slept << seconds
        @now += seconds
        @on_sleep&.call
      end,
      clock: -> { @now }
    )
  end

  def bundle(with_schema: true)
    src = File.join(tmp, "src")
    FileUtils.mkdir_p(File.join(src, "messages"))
    File.write(File.join(src, "README.md"), "read me")
    File.write(File.join(src, "result.schema.json"), JSON.generate(schema)) if with_schema
    yield src if block_given?
    tar = File.join(tmp, "bundle.tar.gz")
    system("tar", "-czf", tar, "-C", src, ".", exception: true)
    tar
  end

  def usage(input, cached = 0, output = 0)
    { input_tokens: input, cached_input_tokens: cached, output_tokens: output }
  end

  def ok(output = good, conversation: "conv-0001", seconds: 100, tokens: usage(1000, 800, 50), denied: 0, commands: nil)
    Triage::AgyRunner::Result.new(
      exit_code: 0, timed_out: false, aborted: false, usage: tokens, command: [], failure_kind: nil, error_message: nil,
      conversation_id: conversation, structured_output: output, had_model_output: true, duration_s: seconds, denied:,
      commands:
    )
  end

  def failed(kind, message = "#{kind} happened", output: true, exit_code: 3, conversation: "conv-0001", seconds: 50,
             tokens: usage(500, 0, 20), commands: 0)
    Triage::AgyRunner::Result.new(
      exit_code: exit_code, timed_out: kind == "timeout", aborted: kind == "aborted", usage: tokens, command: [],
      failure_kind: kind, error_message: message, conversation_id: conversation, structured_output: nil,
      had_model_output: output, duration_s: seconds, commands:
    )
  end

  def outcome(status, message = nil, **rest)
    Triage::Processor::Verifier::Outcome.new(status:, message:, matrix: nil, mismatches: [], unknown: [], points: nil,
                                             bisect: nil, **rest)
  end

  def mismatch
    outcome(:mismatch, "declared outcomes differ: 17/debug declared fail, actual pass",
            matrix: { "cells" => { "17/debug" => { "outcome" => "pass" } } },
            mismatches: [ { "target" => "17/debug", "declared" => "fail", "actual" => "pass" } ])
  end

  def state(of = paths) = JSON.parse(File.read(of.state))

  def at = "Your working directory is #{paths.job_dir}. "

  def write_test(dir, body)
    FileUtils.mkdir_p(File.join(dir, "test"))
    File.write(File.join(dir, "test", "test.json"), body)
  end

  def gone?(path) = !File.exist?(path) && !File.symlink?(path)

  describe "#run" do
    it "builds the report of the verified result, removes the scratch dirs and the job home" do
      runner.steps << lambda do |p, _|
        %w[work verify pgdata custom tmp].each { |d| FileUtils.mkdir_p(File.join(p.job_dir, d, "sub")) }
        ok
      end
      verifier.outcomes << outcome(:ok)

      report = job.run(bundle)

      expect(report.kind).to eq(:upload)
      expect(report.fields).to eq(
        exit_code: 0, timed_out: false, duration_s: 100.0, model: "claude-opus-5-5-high", effort: "high",
        job_dir: paths.job_dir, input_tokens: 1000, cached_input_tokens: 800, output_tokens: 50
      )
      expect(report.result_path).to eq(paths.result)
      expect(JSON.parse(File.read(paths.result))).to eq(good)
      expect(report.files).to eq("test.patch" => File.join(paths.job_dir, "test.patch"),
                                 "logs/agent-stderr.txt" => paths.stderr(1))
      expect(runner.calls).to eq([ { kind: :call, turn: 1, timeout: 3600 } ])
      expect(completer.calls).to eq(1)
      expect(agy_home.built).to eq([ paths.home ])
      expect(verifier.calls).to eq([ good ])
      expect(verifier.unchanged_calls).to eq(1)
      expect(uploads.calls.first).to include(result: good, last_turn: 1)
      expect(state).to include("stage" => "upload", "topic_id" => 7, "run_id" => 42, "server_run_id" => 42,
                               "prompt_version" => "p1", "conversation_id" => "conv-0001", "turn" => 1, "agent_seconds" => 100.0)
      expect(scratch.map { |d| File.join(paths.job_dir, d) }).to all(satisfy { |d| gone?(d) })
      expect(gone?(paths.home)).to be true
      expect(File.file?(paths.parked)).to be true
      expect(File.read(File.join(paths.job_dir, "README.md"))).to eq("read me")
      expect(said).to include("turn 1, timeout 3600s", "verification: ok")
    end

    it "keeps every upload file while it removes the scratch dirs" do
      runner.steps << lambda do |p, _|
        scratch.each { |d| FileUtils.mkdir_p(File.join(p.job_dir, d)) }
        FileUtils.mkdir_p(File.join(p.job_dir, "logs"))
        File.write(File.join(p.job_dir, "logs", "17-debug.txt"), "log")
        ok
      end
      verifier.outcomes << outcome(:ok)
      uploads.extra = { "logs/17-debug.txt" => File.join(paths.job_dir, "logs", "17-debug.txt") }

      report = job.run(bundle)

      expect(report.files.size).to eq(3)
      expect(report.files.values).to all(satisfy { |f| File.file?(f) })
      expect(report.files.values).to all(satisfy { |f| scratch.none? { |d| f.start_with?(File.join(paths.job_dir, d)) } })
    end

    it "removes links and other odd entries from the extracted bundle" do
      tar = bundle do |src|
        File.write(File.join(src, "a.txt"), "a")
        File.link(File.join(src, "a.txt"), File.join(src, "messages", "b.txt"))
        File.symlink("/etc/passwd", File.join(src, "passwd"))
        File.symlink("/etc", File.join(src, "messages", "etc"))
      end
      runner.steps << ok
      verifier.outcomes << outcome(:ok)

      expect(job.run(tar).kind).to eq(:upload)
      %w[a.txt messages/b.txt passwd messages/etc].each do |rel|
        expect(gone?(File.join(paths.job_dir, rel))).to be(true), rel
      end
      expect(File.file?(File.join(paths.job_dir, "README.md"))).to be true
      expect(File.file?(paths.bundle)).to be true
    end

    it "takes the structured output, never a result.json of the job dir" do
      runner.steps << lambda do |p, _|
        File.write(File.join(p.job_dir, "result.json"), JSON.generate(not_a_bug))
        ok
      end
      verifier.outcomes << outcome(:ok)

      job.run(bundle)

      expect(verifier.calls).to eq([ good ])
      expect(JSON.parse(File.read(paths.result))).to eq(good)
    end

    it "validates against the schema copied at unpack time, not the job dir's" do
      runner.steps << lambda do |p, _|
        File.write(File.join(p.job_dir, "result.schema.json"), "{}")
        ok(bad)
      end
      runner.steps << ok

      verifier.outcomes << outcome(:ok)

      report = job.run(bundle)

      expect(report.fields[:exit_code]).to eq(0)
      expect(verifier.calls).to eq([ good ])
      correction = runner.calls[1]
      expect(correction).to include(kind: :resume, turn: 2, timeout: 1200, conversation_id: "conv-0001")
      expect(correction[:message]).to include("does not match result.schema.json", "/verdict")
    end

    it "fails with schema when the output is invalid after the correction turn" do
      runner.steps << ok(bad) << ok(bad)

      report = job.run(bundle)

      expect(report.kind).to eq(:upload)
      expect(report.fields).to include(exit_code: 1, failure_kind: "schema", timed_out: false)
      expect(report.fields[:error_message]).to start_with("result does not match the schema: ")
      expect(report.fields[:stderr_tail]).to eq("stderr of turn 2\n")
      expect(report.result_path).to be_nil
      expect(report.files).to eq({})
      expect(verifier.calls).to be_empty
      expect(runner.calls.size).to eq(2)
    end

    it "gives a mismatch a correction turn with the feedback and the retry timeout" do
      runner.steps << lambda do |p, _|
        write_test(p.job_dir, "v1")
        ok
      end
      runner.steps << lambda do |p, _|
        write_test(p.job_dir, "v2")
        ok
      end
      verifier.outcomes << mismatch << outcome(:ok)

      report = job.run(bundle)

      expect(report.fields[:exit_code]).to eq(0)
      expect(report.result_path).to eq(paths.result)
      expect(runner.calls[1]).to eq(kind: :resume, turn: 2, timeout: 1200, conversation_id: "conv-0001",
                                    message: "#{at}This correction turn has 20 minutes.\n#{Triage::Processor::Verifier.feedback(mismatch)}")
      expect(state["retry_turns_used"]).to eq(1)
      expect(said).to include("verification: mismatch", "verification: ok")
    end

    it "fails with verify when the mismatch stays" do
      runner.steps << ok << ok
      verifier.outcomes << mismatch << mismatch

      report = job.run(bundle)

      expect(report.fields).to include(exit_code: 1, failure_kind: "verify",
                                       error_message: "declared outcomes differ: 17/debug declared fail, actual pass")
      expect(report.result_path).to be_nil
      expect(report.files).to eq({})
      expect(uploads.calls).to be_empty
      expect(state["stage"]).to eq("upload")
    end

    it "uploads after an :unknown that stays" do
      runner.steps << ok << ok
      verifier.outcomes << outcome(:unknown, "no declared outcome for 19/debug") << outcome(:unknown)

      report = job.run(bundle)

      expect(report.fields[:exit_code]).to eq(0)
      expect(report.result_path).to eq(paths.result)
      expect(runner.calls.size).to eq(2)
    end

    it "fails with processor on :failed, without a correction turn" do
      runner.steps << ok
      verifier.outcomes << outcome(:failed, "pgt matrix exited with 2: broken")

      report = job.run(bundle)

      expect(report.fields).to include(exit_code: 1, failure_kind: "processor",
                                       error_message: "pgt matrix exited with 2: broken")
      expect(runner.calls.size).to eq(1)
    end

    it "does not ask whether the test changed after :none" do
      runner.steps << ok(not_a_bug.merge("test" => nil))
      verifier.outcomes << outcome(:none)

      report = job.run(bundle)

      expect(report.fields[:exit_code]).to eq(0)
      expect(verifier.unchanged_calls).to eq(0)
    end

    it "fails with verify when the test files changed after verification" do
      runner.steps << ok
      verifier.outcomes << outcome(:ok)
      verifier.unchanged = false

      report = job.run(bundle)

      expect(report.fields).to include(failure_kind: "verify", error_message: "test files changed after verification")
      expect(report.files).to eq({})
    end

    it "reports a leak by file name, without the token and without files" do
      runner.steps << ok
      log = File.join(paths.job_dir, "logs", "17-debug.txt")
      uploads.extra = { "logs/17-debug.txt" => log }
      verifier.outcomes << lambda do |_, _|
        FileUtils.mkdir_p(File.dirname(log))
        File.write(log, "token #{secret} here")
        outcome(:ok)
      end

      report = job.run(bundle)

      expect(report.fields).to include(exit_code: 1, failure_kind: "leak", error_message: "token found in logs/17-debug.txt")
      expect(report.fields.values.join).not_to include(secret)
      expect(report.files).to eq({})
      expect(report.result_path).to be_nil
    end

    it "checks the result for the token" do
      runner.steps << ok(good.merge("summary" => "token #{secret} here"))
      verifier.outcomes << outcome(:ok)

      report = job.run(bundle)

      expect(report.fields).to include(failure_kind: "leak", error_message: "token found in result.json")
    end

    it "checks a failure message for the token" do
      runner.steps << ok << ok
      verifier.outcomes << outcome(:invalid, "pgt pack exited with 1: #{secret}") << outcome(:invalid, "pgt pack exited with 1: #{secret}")

      report = job.run(bundle)

      expect(report.fields).to include(failure_kind: "leak", error_message: "token found in error_message")
      expect(report.fields.values.join).not_to include(secret)
    end

    it "reports the usage of the last turn that has any, not a sum" do
      runner.steps << failed("usage_limit", tokens: usage(500, 100, 10))
      runner.steps << ok(tokens: usage(3000, 2000, 300))
      runner.steps << ok(tokens: usage(0))
      verifier.outcomes << mismatch << outcome(:ok)

      report = job.run(bundle)

      expect(report.fields).to include(input_tokens: 3000, cached_input_tokens: 2000, output_tokens: 300)
    end

    it "sums the usage of every turn for a runner that reports each turn on its own" do
      runner.cumulative = false
      runner.steps << failed("usage_limit", tokens: usage(500, 100, 10))
      runner.steps << ok(tokens: usage(3000, 2000, 300))
      runner.steps << ok(tokens: usage(0))
      verifier.outcomes << mismatch << outcome(:ok)

      report = job.run(bundle)

      expect(report.fields).to include(input_tokens: 3500, cached_input_tokens: 2100, output_tokens: 310)
      expect(state["usage"]).to eq("input_tokens" => 3500, "cached_input_tokens" => 2100, "output_tokens" => 310)
    end

    it "sums on top of the usage a parked job saved" do
      overrides[:on_limit] = "stop"
      runner.cumulative = false
      runner.steps << failed("usage_limit", tokens: usage(500, 100, 10))
      expect(job.run(bundle).kind).to eq(:parked)
      expect(state["usage"]).to eq("input_tokens" => 500, "cached_input_tokens" => 100, "output_tokens" => 10)

      runner.steps << ok(tokens: usage(1000, 0, 90))
      verifier.outcomes << outcome(:ok)
      report = job.resume

      expect(report.fields).to include(input_tokens: 1500, cached_input_tokens: 100, output_tokens: 100)
    end

    describe "a usage limit" do
      it "parks, waits for the quota reset and continues the conversation" do
        quota.verdict = [ :wait, @now + 3660, "5-hour limit: 3% left" ]
        runner.steps << failed("usage_limit", "You have exhausted your quota on this model.", seconds: 200)
        runner.steps << ok(seconds: 100)
        verifier.outcomes << outcome(:ok)
        parked = []
        @on_sleep = -> { parked << File.exist?(paths.parked) }

        report = job.run(bundle)

        expect(report.kind).to eq(:upload)
        expect(report.fields[:exit_code]).to eq(0)
        expect(parked).not_to be_empty
        expect(parked).to all(be true)
        expect(slept.sum).to eq(3660)
        expect(slept.max).to eq(30)
        expect(runner.calls[1]).to eq(kind: :resume, turn: 2, timeout: 3400, conversation_id: "conv-0001",
                                      message: "#{at}#{described_class::CONTINUE} You have 56 minutes left in this turn.")
        expect(state["agent_seconds"]).to eq(300.0)
        expect(report.fields[:duration_s]).to eq(300.0)
        expect(quota.nows).to eq([ Time.utc(2026, 12, 1, 10) ])
        expect(File.file?(paths.parked)).to be true
        expect(said.grep(/waiting until/)).to eq([ "parked, usage_limit: You have exhausted your quota on this model., " \
                                                     "waiting until 2026-12-01T11:01:00Z" ])
      end

      it "waits limit_retry_s when the quota says go or can not be read" do
        quota.error = Triage::Processor::Quota::Error.new("quota check timed out")
        runner.steps << failed("usage_limit") << ok
        verifier.outcomes << outcome(:ok)

        expect(job.run(bundle).kind).to eq(:upload)
        expect(slept.sum).to eq(900)
      end

      it "gives the resumed turn at least 300 seconds and says so" do
        runner.steps << failed("usage_limit", seconds: 3500) << ok
        verifier.outcomes << outcome(:ok)

        job.run(bundle)

        expect(runner.calls[1]).to include(
          timeout: 300, message: "#{at}#{described_class::CONTINUE} You have 5 minutes left in this turn."
        )
      end

      it "says the minutes left of the turn budget" do
        runner.steps << failed("usage_limit", seconds: 2100) << ok
        verifier.outcomes << outcome(:ok)

        job.run(bundle)

        expect(runner.calls[1]).to include(
          timeout: 1500, message: "#{at}#{described_class::CONTINUE} You have 25 minutes left in this turn."
        )
      end

      it "parks at once with on_limit stop" do
        overrides[:on_limit] = "stop"
        runner.steps << failed("usage_limit", "You have exhausted your quota on this model.")

        report = job.run(bundle)

        expect(report.kind).to eq(:parked)
        expect(report.reason).to include("exhausted your quota")
        expect(File.file?(paths.parked)).to be true
        expect(state).to include("stage" => "agent", "conversation_id" => "conv-0001")
        expect(quota.reads).to eq(0)
        expect(File.directory?(paths.home)).to be true
      end

      it "parks when the stop flag is set during the wait" do
        runner.steps << failed("usage_limit")
        @on_sleep = -> { stop.set! }

        report = job.run(bundle)

        expect(report.kind).to eq(:parked)
        expect(slept.size).to eq(1)
        expect(File.file?(paths.parked)).to be true
      end

      it "parks when the quota says stop" do
        quota.verdict = [ :stop, "weekly limit: 1% left, resets 2026-12-05T00:00:00Z" ]
        runner.steps << failed("usage_limit")

        report = job.run(bundle)

        expect(report.kind).to eq(:parked)
        expect(report.reason).to eq("weekly limit: 1% left, resets 2026-12-05T00:00:00Z")
        expect(slept).to be_empty
        expect(state["parked_reason"]).to eq(report.reason)
      end

      it "parks at the 13th limit of a job" do
        13.times { runner.steps << failed("usage_limit") }

        report = job.run(bundle)

        expect(report.kind).to eq(:parked)
        expect(report.reason).to eq("usage limit hit 12 times")
        expect(runner.calls.size).to eq(13)
        expect(slept.sum).to eq(12 * 900)
      end

      it "stops when the quota read finds no login" do
        quota.error = Triage::Processor::AgyHome::NoLogin.new("agy login rejected, run: task triage-login")
        runner.steps << failed("usage_limit")

        report = job.run(bundle)

        expect(report.kind).to eq(:stopped)
        expect(report.reason).to eq("auth: agy login rejected, run: task triage-login")
        expect(File.file?(paths.parked)).to be true
      end

      it "stops on any runner's missing login" do
        quota.error = Triage::Processor::NoLogin.new("login rejected, run: task triage-login")
        runner.steps << failed("usage_limit")

        report = job.run(bundle)

        expect(report.kind).to eq(:stopped)
        expect(report.reason).to eq("auth: login rejected, run: task triage-login")
      end
    end

    describe "a refusal" do
      [ true, false ].each do |output|
        it "fails the job as refused after that one turn, #{output ? "with" : "without"} model output" do
          runner.name = "codex"
          runner.steps << failed("refused", "This content was flagged for possible cybersecurity risk.", output:)

          report = job.run(bundle)

          expect(report.kind).to eq(:upload)
          expect(report.fields).to include(exit_code: 3, failure_kind: "refused",
                                           error_message: "This content was flagged for possible cybersecurity risk.")
          expect(runner.calls.size).to eq(1)
          expect(slept).to be_empty
          expect(state).to include("stage" => "upload", "parks" => 0, "unknown_failures" => 0)
          expect(state["parked_reason"]).to eq("the report waits for its upload")
        end
      end
    end

    describe "a failure without model output" do
      it "waits limit_retry_s once and tries again" do
        runner.steps << failed("agent", "agy failed (exit 3)", output: false, conversation: nil) << ok
        verifier.outcomes << outcome(:ok)

        report = job.run(bundle)

        expect(report.fields[:exit_code]).to eq(0)
        expect(slept.sum).to eq(900)
        expect(quota.reads).to eq(0)
        expect(runner.calls.map { |c| c[:kind] }).to eq(%i[call call])
      end

      it "stops the second time and leaves the job parked" do
        runner.steps << failed("agent", "agy failed (exit 3)", output: false)
        runner.steps << failed("agent", "agy failed (exit 3)\nmore", output: false)

        report = job.run(bundle)

        expect(report.kind).to eq(:stopped)
        expect(report.reason).to eq("agy failed twice without model output: agy failed (exit 3)")
        expect(File.file?(paths.parked)).to be true
        expect(state["unknown_failures"]).to eq(2)
      end

      it "names the runner that failed" do
        runner.name = "codex"
        2.times { runner.steps << failed("agent", "codex failed (exit 1)", output: false) }

        expect(job.run(bundle).reason).to eq("codex failed twice without model output: codex failed (exit 1)")
      end
    end

    %w[auth capacity sandbox aborted].each do |kind|
      it "stops on #{kind}, leaving the job parked" do
        runner.steps << failed(kind, "#{kind} trouble")

        report = job.run(bundle)

        expect(report.kind).to eq(:stopped)
        expect(report.reason).to eq("#{kind}: #{kind} trouble")
        expect(File.file?(paths.parked)).to be true
        expect(File.directory?(paths.home)).to be true
        expect(uploads.calls).to be_empty
      end
    end

    it "stops on sandbox once per job, and fails the job as agent the second time" do
      runner.steps << failed("sandbox", "agy denied 2 actions and ran no command of the agent")
      first = job.run(bundle)
      expect(first).to have_attributes(kind: :stopped, reason: "sandbox: agy denied 2 actions and ran no command of the agent")
      expect(state).to include("sandbox_stops" => 1, "stage" => "agent")
      expect(File.file?(paths.parked)).to be true

      runner.steps << failed("sandbox", "agy denied 1 actions and ran no command of the agent")
      report = job.resume

      expect(report.kind).to eq(:upload)
      expect(report.fields).to include(failure_kind: "agent", exit_code: 3,
                                       error_message: "agy denied the agent's actions again and it ran no command")
      expect(runner.calls.map { |c| c[:kind] }).to eq(%i[call resume])
      expect(state).to include("sandbox_stops" => 1, "stage" => "upload")
    end

    it "goes on with a note after a turn agy ended at a refused action" do
      runner.steps << failed("denied", "permission check failed for unsandboxed \"curl x\"", exit_code: 0, commands: 3)
      runner.steps << ok
      verifier.outcomes << outcome(:ok)

      report = job.run(bundle)

      expect(report.kind).to eq(:upload)
      expect(runner.calls.map { |c| c[:kind] }).to eq(%i[call resume])
      message = runner.calls.last[:message]
      expect(message).to include(format(described_class::DENIED, runner: "agy"))
      expect(message).to include("agy refused your last action, and that ended your turn.")
      expect(message).to include("agy said: permission check failed for unsandboxed \"curl x\"")
      expect(message).to include("minutes left in this turn")
      expect(state).to include("denials" => 1, "commands" => 3, "notice" => nil)
    end

    it "fails the job as agent at the fourth refusal" do
      4.times { runner.steps << failed("denied", "permission check failed", exit_code: 0, commands: 1) }

      report = job.run(bundle)

      expect(report.fields).to include(failure_kind: "agent",
                                       error_message: "agy refused the agent's actions 4 times: permission check failed")
      expect(runner.calls.size).to eq(4)
    end

    it "takes a sandbox turn for a refusal once commands of the job have run" do
      runner.steps << failed("denied", "permission check failed", exit_code: 0, commands: 2)
      runner.steps << failed("sandbox", "agy denied 1 actions and ran no command of the agent", exit_code: 0)
      runner.steps << ok
      verifier.outcomes << outcome(:ok)

      expect(job.run(bundle).kind).to eq(:upload)
      expect(state).to include("denials" => 2, "sandbox_stops" => 0)
    end

    it "stops on every sandbox turn with the preflight off" do
      overrides[:sandbox_preflight] = false
      runner.steps << failed("sandbox", "agy denied 2 actions and ran no command of the agent")
      expect(job.run(bundle).kind).to eq(:stopped)
      runner.steps << failed("sandbox", "agy denied 1 actions and ran no command of the agent")

      report = job.resume

      expect(report).to have_attributes(kind: :stopped, reason: "sandbox: agy denied 1 actions and ran no command of the agent")
      expect(state).to include("sandbox_stops" => 2, "stage" => "agent")
      expect(File.file?(paths.parked)).to be true
    end

    it "says how many commands ran and how many actions agy denied in each turn" do
      runner.steps << ok(denied: 2, commands: 7)
      verifier.outcomes << outcome(:ok)

      job.run(bundle)

      expect(said).to include("turn 1 ended, 7 commands, 2 actions denied by agy")
    end

    it "names the runner in its turn lines" do
      runner.name = "codex"
      runner.steps << ok(commands: 3)
      verifier.outcomes << outcome(:ok)

      job.run(bundle)

      expect(said).to include("turn 1 ended, 3 commands, 0 actions denied by codex")
    end

    describe "a sandbox turn after commands of the job ran" do
      let(:sandboxed) { "all 1 commands of the agent failed in the sandbox: bwrap" }

      def sequence
        runner.steps << failed("agent", "no answer", output: false, commands: 2)
        runner.steps << failed("sandbox", sandboxed, exit_code: 0)
      end

      it "is a refusal when one ends the runner's turn: the conversation goes on with the note" do
        sequence
        runner.steps << ok
        verifier.outcomes << outcome(:ok)

        expect(job.run(bundle).kind).to eq(:upload)

        expect(runner.calls.last[:message]).to include("agy refused your last action, and that ended your turn.",
                                                       "agy said: #{sandboxed}")
        expect(state).to include("denials" => 1, "sandbox_stops" => 0, "commands" => 2)
      end

      it "stops once and then fails the job as agent when the runner's turn goes on after a refusal" do
        runner.name = "codex"
        runner.refusal_ends = false
        sequence

        first = job.run(bundle)

        expect(first).to have_attributes(kind: :stopped, reason: "sandbox: #{sandboxed}")
        expect(state).to include("denials" => 0, "sandbox_stops" => 1, "commands" => 2)
        expect(File.file?(paths.parked)).to be true

        runner.steps << failed("sandbox", sandboxed)
        report = job.resume

        expect(report.kind).to eq(:upload)
        expect(report.fields).to include(failure_kind: "agent", exit_code: 3,
                                         error_message: "codex denied the agent's actions again and it ran no command")
        expect(state).to include("denials" => 0, "sandbox_stops" => 1)
        expect(runner.calls.map { |c| c[:message].to_s }.join).not_to include("refused your last action")
      end
    end

    it "uploads a timeout" do
      runner.steps << failed("timeout", "print timeout", exit_code: nil)

      report = job.run(bundle)

      expect(report.kind).to eq(:upload)
      expect(report.fields).to include(exit_code: 1, timed_out: true, failure_kind: "timeout",
                                       error_message: "print timeout", stderr_tail: "stderr of turn 1\n")
      expect(report.result_path).to be_nil
      expect(report.files).to eq({})
      expect(gone?(paths.home)).to be true
    end

    it "uploads an agent failure with model output" do
      runner.steps << failed("agent", "no structured output", exit_code: 0)

      report = job.run(bundle)

      expect(report.fields).to include(exit_code: 1, failure_kind: "agent", error_message: "no structured output")
    end

    it "keeps a non-zero exit code of the agent" do
      runner.steps << failed("agent", "model error", exit_code: 3)

      expect(job.run(bundle).fields).to include(exit_code: 3, failure_kind: "agent")
    end

    it "fails with processor on a Completer::Error" do
      completer.error = Triage::Processor::Completer::Error.new("no mirror at /x/repo.git")

      report = job.run(bundle)

      expect(report.kind).to eq(:upload)
      expect(report.fields).to include(
        exit_code: 1, failure_kind: "processor",
        error_message: "Triage::Processor::Completer::Error: no mirror at /x/repo.git"
      )
      expect(report.fields).not_to have_key(:stderr_tail)
      expect(runner.calls).to be_empty
      expect(state["stage"]).to eq("upload")
    end

    it "fails with processor when a collaborator raises in the verify step" do
      runner.steps << ok
      verifier.outcomes << ->(_, _) { raise "boom" }

      report = job.run(bundle)

      expect(report.fields).to include(failure_kind: "processor", error_message: "RuntimeError: boom")
      expect(gone?(paths.home)).to be true
      expect(state["stage"]).to eq("upload")
    end

    it "does not rescue exceptions outside StandardError" do
      runner.steps << ->(_, _) { raise crash }

      expect { job.run(bundle) }.to raise_error(crash)
    end

    it "fails with processor when the bundle can not be extracted" do
      tar = File.join(tmp, "broken.tar.gz")
      File.write(tar, "not a tarball")

      report = job.run(tar)

      expect(report.fields).to include(failure_kind: "processor")
      expect(report.fields[:error_message]).to start_with("bundle can not be extracted")
      expect(completer.calls).to eq(0)
    end

    it "fails with processor when the bundle has no schema" do
      report = job.run(bundle(with_schema: false))

      expect(report.fields).to include(failure_kind: "processor", error_message: "the bundle has no result.schema.json")
    end

    it "stops when the job home can not be built and removes the job, which has nothing to resume" do
      agy_home.no_login = true

      report = job.run(bundle)

      expect(report.kind).to eq(:stopped)
      expect(report.reason).to eq("auth: agy login token is missing, run: task triage-login")
      expect(runner.calls).to be_empty
      expect(gone?(paths.job_dir)).to be true
      expect(gone?(paths.ctl_dir)).to be true
    end
  end

  describe "a stop during verification" do
    it "stops without an upload when the flag is set while the verifier runs" do
      runner.steps << lambda do |p, _|
        FileUtils.mkdir_p(File.join(p.job_dir, "work", "x"))
        ok
      end
      verifier.outcomes << lambda do |_, _|
        stop.set!
        outcome(:failed, "pgt matrix was aborted")
      end

      report = job.run(bundle)

      expect(report.kind).to eq(:stopped)
      expect(report.reason).to eq("stopped during verification")
      expect(state).to include("stage" => "verify", "parked_reason" => "stopped during verification")
      expect(File.file?(paths.parked)).to be true
      expect(File.directory?(paths.home)).to be true
      expect(File.directory?(File.join(paths.job_dir, "work", "x"))).to be true
      expect(uploads.calls).to be_empty
      expect(runner.calls.size).to eq(1)
    end

    it "discards an :ok outcome measured while stopping" do
      runner.steps << ok
      verifier.outcomes << lambda do |_, _|
        stop.set!
        outcome(:ok)
      end

      report = job.run(bundle)

      expect(report.kind).to eq(:stopped)
      expect(uploads.calls).to be_empty
      expect(state["stage"]).to eq("verify")
      expect(File.file?(paths.parked)).to be true
    end

    it "does not start the verification when the flag is set before it" do
      runner.steps << lambda do |_, _|
        stop.set!
        ok
      end

      expect(job.run(bundle).reason).to eq("stopped during verification")
      expect(verifier.calls).to be_empty
    end

    it "runs the verification again on resume and uploads" do
      runner.steps << ok
      verifier.outcomes << lambda do |_, _|
        @now += 40
        stop.set!
        outcome(:failed, "pgt matrix was aborted")
      end
      job.run(bundle)
      verifier.outcomes << lambda do |_, _|
        @now += 30
        outcome(:ok)
      end

      report = job(paths, claim, stop_flag: Lineage::Processor::StopFlag.new).resume

      expect(report.kind).to eq(:upload)
      expect(report.fields).to include(exit_code: 0, duration_s: 170.0)
      expect(report.result_path).to eq(paths.result)
      expect(verifier.calls).to eq([ good, good ])
      expect(runner.calls.size).to eq(1)
      expect(File.file?(paths.parked)).to be true
      expect(state["stage"]).to eq("upload")
    end
  end

  describe "an interrupted correction turn" do
    let(:feedback) { Triage::Processor::Verifier.feedback(mismatch) }

    it "is sent again after a usage limit without model output, within one budget" do
      runner.steps << ok
      runner.steps << failed("usage_limit", output: false, seconds: 700)
      runner.steps << lambda do |p, _|
        write_test(p.job_dir, "v2")
        ok
      end
      verifier.outcomes << mismatch << outcome(:ok)

      report = job.run(bundle)

      expect(report.fields[:exit_code]).to eq(0)
      expect(runner.calls[1]).to include(kind: :resume, turn: 2, timeout: 1200,
                                         message: "#{at}This correction turn has 20 minutes.\n#{feedback}")
      expect(runner.calls[2]).to include(kind: :resume, turn: 3, timeout: 500,
                                         message: "#{at}#{described_class::RESEND}\n\nThis correction turn has 8 minutes.\n#{feedback}")
      expect(state).to include("pending_message" => nil, "correction_seconds" => 800.0)
    end

    it "is sent again on resume after a stop as it started" do
      runner.steps << ok << failed("aborted", "aborted", output: false, exit_code: nil, seconds: 0)
      verifier.outcomes << mismatch
      expect(job.run(bundle).kind).to eq(:stopped)
      expect(state).to include("stage" => "agent", "pending_message" => feedback)
      runner.steps << lambda do |p, _|
        write_test(p.job_dir, "v2")
        ok
      end
      verifier.outcomes << outcome(:ok)

      report = job.resume

      expect(report.fields[:exit_code]).to eq(0)
      expect(runner.calls[2]).to include(kind: :resume, turn: 3, timeout: 1200,
                                         message: "#{at}#{described_class::RESEND}\n\nThis correction turn has 20 minutes.\n#{feedback}")
    end

    it "is not sent again once the agent answered it" do
      runner.steps << ok << failed("usage_limit", output: true) << ok
      verifier.outcomes << mismatch

      job.run(bundle)

      expect(runner.calls[2][:message]).to eq("#{at}#{described_class::CONTINUE} You have 19 minutes left in this turn.")
    end
  end

  describe "the verification after a correction turn" do
    let(:first) { outcome(:unknown, "no declared outcome for 19/debug") }

    it "reuses the first outcome when nothing it depends on changed" do
      later = not_a_bug
      runner.steps << lambda do |p, _|
        write_test(p.job_dir, "v1")
        ok
      end
      runner.steps << ok(later)
      verifier.outcomes << first

      report = job.run(bundle)

      expect(report.fields[:exit_code]).to eq(0)
      expect(verifier.calls.size).to eq(1)
      expect(uploads.calls.first).to include(result: later, outcome: first)
      expect(JSON.parse(File.read(paths.result))).to eq(later)
    end

    it "runs again after a changed test/test.json" do
      runner.steps << lambda do |p, _|
        write_test(p.job_dir, "v1")
        ok
      end
      runner.steps << lambda do |p, _|
        write_test(p.job_dir, "v2")
        ok
      end
      verifier.outcomes << first << outcome(:ok)

      job.run(bundle)

      expect(verifier.calls.size).to eq(2)
    end

    it "runs again after a changed fix" do
      fix = { "status" => "found", "commits" => [ { "sha" => "a1" * 20, "version" => "17" } ], "evidence" => "" }
      runner.steps << ok(good.merge("fix" => fix))
      runner.steps << ok(good.merge("fix" => fix.merge("commits" => [ { "sha" => "b2" * 20, "version" => "17" } ])))
      verifier.outcomes << first << outcome(:ok)

      job.run(bundle)

      expect(verifier.calls.size).to eq(2)
    end

    it "runs again when the first verification verified no test" do
      verifier.verified_patch = nil
      runner.steps << ok << ok
      verifier.outcomes << outcome(:invalid, "test/test.json is missing or not a regular file") << outcome(:ok)

      report = job.run(bundle)

      expect(verifier.calls.size).to eq(2)
      expect(report.fields[:exit_code]).to eq(0)
    end

    it "tells the agent that a reused test stays as it is" do
      reused = good.merge("test" => { "reused_from" => 9 })
      first_reused = outcome(:unknown, "the reused test's stored outcomes differ",
                             mismatches: [ { "target" => "17/debug", "declared" => "fail", "actual" => "pass" } ])
      runner.steps << ok(reused) << ok(reused)
      verifier.outcomes << first_reused

      job.run(bundle)

      expect(runner.calls[1][:message]).to eq(
        "#{at}This correction turn has 20 minutes.\n#{Triage::Processor::Verifier.feedback(first_reused, reused: true)}"
      )
      expect(runner.calls[1][:message]).to include(Triage::Processor::Verifier::REUSED_ADVICE)
    end

    it "runs again after a :mismatch when a file under test/ was edited without packing" do
      runner.steps << lambda do |p, _|
        write_test(p.job_dir, "v1")
        File.write(File.join(p.job_dir, "test", "x.sql"), "select 1;")
        ok
      end
      runner.steps << lambda do |p, _|
        File.write(File.join(p.job_dir, "test", "x.sql"), "select 2;")
        ok
      end
      verifier.outcomes << mismatch << outcome(:ok)

      report = job.run(bundle)

      expect(verifier.calls.size).to eq(2)
      expect(report.fields[:exit_code]).to eq(0)
    end

    it "runs again after an :unknown when a file under test/ was edited without packing" do
      runner.steps << lambda do |p, _|
        write_test(p.job_dir, "v1")
        File.write(File.join(p.job_dir, "test", "x.sql"), "select 1;")
        ok
      end
      runner.steps << lambda do |p, _|
        File.write(File.join(p.job_dir, "test", "x.sql"), "select 2;")
        ok
      end
      verifier.outcomes << first << outcome(:ok)

      job.run(bundle)

      expect(verifier.calls.size).to eq(2)
    end

    it "runs again after a file was added under test/" do
      runner.steps << lambda do |p, _|
        write_test(p.job_dir, "v1")
        ok
      end
      runner.steps << lambda do |p, _|
        File.write(File.join(p.job_dir, "test", "y.sql"), "")
        ok
      end
      verifier.outcomes << first << outcome(:ok)

      job.run(bundle)

      expect(verifier.calls.size).to eq(2)
    end

    it "runs again after the correction turn wrote a points.json" do
      runner.steps << ok
      runner.steps << lambda do |p, _|
        File.write(File.join(p.job_dir, "points.json"), "{}")
        ok
      end
      verifier.outcomes << first << outcome(:ok)

      job.run(bundle)

      expect(verifier.calls.size).to eq(2)
    end

    it "reuses after a correction turn that left the proof file the verifier kept" do
      runner.steps << ok << ok
      verifier.outcomes << lambda do |p, _|
        File.write(File.join(p.job_dir, "bisect.json"), "{}")
        first
      end

      report = job.run(bundle)

      expect(verifier.calls.size).to eq(1)
      expect(report.fields[:exit_code]).to eq(0)
    end

    it "runs again after the correction turn rewrote the proof file the verifier kept" do
      runner.steps << ok
      runner.steps << lambda do |p, _|
        File.delete(File.join(p.job_dir, "bisect.json"))
        File.write(File.join(p.job_dir, "bisect.json"), "{}")
        ok
      end
      verifier.outcomes << lambda do |p, _|
        File.write(File.join(p.job_dir, "bisect.json"), "{}")
        first
      end
      verifier.outcomes << outcome(:ok)

      job.run(bundle)

      expect(verifier.calls.size).to eq(2)
    end

    it "fails with verify on a reused mismatch without running again" do
      runner.steps << ok << ok
      verifier.outcomes << mismatch

      report = job.run(bundle)

      expect(report.fields).to include(failure_kind: "verify")
      expect(verifier.calls.size).to eq(1)
    end
  end

  describe "the server's rules" do
    let(:broken) { good.merge("verdict" => "already_fixed") }

    it "give a result that breaks one a correction turn, before any verification" do
      runner.steps << ok(broken) << ok
      verifier.outcomes << outcome(:ok)

      report = job.run(bundle)

      expect(report.fields[:exit_code]).to eq(0)
      expect(verifier.calls).to eq([ good ])
      expect(runner.calls[1][:message]).to eq(
        "#{at}This correction turn has 20 minutes.\n#{described_class::RULES_HEAD}\n" \
        "- impact needed exactly with confirmed_bug\n#{Triage::Processor::Verifier::FINAL}"
      )
      expect(said).to include("result breaks the server's rules, 1 errors")
    end

    it "fail the run as schema when the result still breaks one after the correction turn" do
      runner.steps << ok(broken) << ok(broken)

      report = job.run(bundle)

      expect(report.fields).to include(failure_kind: "schema",
                                       error_message: "result breaks the server's rules: impact needed exactly with confirmed_bug")
      expect(verifier.calls).to be_empty
    end

    it "are not looked at while the schema fails" do
      runner.steps << ok(bad) << ok(bad)

      report = job.run(bundle)

      expect(report.fields[:error_message]).to start_with("result does not match the schema: ")
      expect(runner.calls[1][:message]).to include("does not match result.schema.json")
      expect(runner.calls[1][:message]).not_to include(described_class::RULES_HEAD)
    end
  end

  describe "the measured table" do
    let(:table) do
      outcome(:ok, matrix: { "cells" => { "15/debug" => { "outcome" => "pass" }, "17/debug" => { "outcome" => "fail" } } })
    end
    let(:wrong) { good.merge("affected_versions" => %w[15]) }

    it "gets a correction turn for a conflict and uploads once it is corrected, reusing the verification" do
      runner.steps << ok(wrong) << ok
      verifier.outcomes << table

      report = job.run(bundle)

      expect(report.fields[:exit_code]).to eq(0)
      expect(report.result_path).to eq(paths.result)
      expect(verifier.calls).to eq([ wrong ])
      message = runner.calls[1][:message]
      expect(message).to include("Verification: ok.", "#{Triage::Processor::Verifier::CONFLICTS}\n" \
                                 "- 17 fails in the matrix but is not in affected_versions\n" \
                                 "- 15 is in affected_versions but none of its cells fails")
      expect(said).to include("verification reused: ok")
      expect(JSON.parse(File.read(paths.result))).to eq(good)
    end

    it "fails with verify when the conflict stays after the correction turn" do
      runner.steps << ok(wrong) << ok(wrong)
      verifier.outcomes << table

      report = job.run(bundle)

      expect(report.fields).to include(
        failure_kind: "verify",
        error_message: "17 fails in the matrix but is not in affected_versions; 15 is in affected_versions but none of its cells fails"
      )
      expect(report.files).to eq({})
      expect(uploads.calls).to be_empty
    end

    it "fails with verify at once without a correction turn left" do
      overrides[:retry_turns] = 0
      runner.steps << ok(wrong)
      verifier.outcomes << table

      expect(job.run(bundle).fields).to include(failure_kind: "verify")
      expect(runner.calls.size).to eq(1)
    end

    it "lists the conflicts of an :unknown outcome with its feedback" do
      unknown = outcome(:unknown, "no declared outcome for 15/debug", matrix: table.matrix, unknown: [ "15/debug" ])
      runner.steps << ok(wrong) << ok
      verifier.outcomes << unknown

      job.run(bundle)

      expect(runner.calls[1][:message]).to include(Triage::Processor::Verifier::CONFLICTS,
                                                   "15/debug: measured pass")
    end

    it "refuses already_fixed with a failing cell" do
      fixed = good.merge("verdict" => "already_fixed", "impact" => nil, "affected_versions" => [])
      runner.steps << ok(fixed) << ok(fixed)
      verifier.outcomes << table

      report = job.run(bundle)

      expect(report.fields[:failure_kind]).to eq("verify")
      expect(report.fields[:error_message]).to include("fixed on some branches only is confirmed_bug")
    end

    it "allows versions the matrix did not run" do
      runner.steps << ok(good.merge("affected_versions" => %w[14 17]))
      verifier.outcomes << table

      report = job.run(bundle)

      expect(report.fields[:exit_code]).to eq(0)
      expect(runner.calls.size).to eq(1)
    end
  end

  describe "stale server pid files" do
    let(:outside) { File.join(tmp, "outside") }

    before do
      FileUtils.mkdir_p(File.join(outside, "17"))
      File.write(File.join(outside, "17", "postmaster.pid"), "1")
    end

    it "are removed before every later turn, without following links" do
      runner.steps << lambda do |p, _|
        %w[17 18].each { |t| FileUtils.mkdir_p(File.join(p.job_dir, "pgdata", t)) }
        File.write(File.join(p.job_dir, "pgdata", "17", "postmaster.pid"), "123")
        File.symlink(File.join(outside, "17", "postmaster.pid"), File.join(p.job_dir, "pgdata", "18", "postmaster.pid"))
        File.symlink(File.join(outside, "17"), File.join(p.job_dir, "pgdata", "19"))
        failed("usage_limit")
      end
      left = nil
      runner.steps << lambda do |p, _|
        left = %w[17 18].reject { |t| gone?(File.join(p.job_dir, "pgdata", t, "postmaster.pid")) }
        ok
      end
      verifier.outcomes << outcome(:ok)

      job.run(bundle)

      expect(left).to eq([])
      expect(File.read(File.join(outside, "17", "postmaster.pid"))).to eq("1")
    end

    it "are not looked for through a symlinked pgdata" do
      runner.steps << lambda do |p, _|
        File.symlink(outside, File.join(p.job_dir, "pgdata"))
        failed("usage_limit")
      end
      runner.steps << ok
      verifier.outcomes << outcome(:ok)

      job.run(bundle)

      expect(File.read(File.join(outside, "17", "postmaster.pid"))).to eq("1")
      expect(runner.calls.size).to eq(2)
    end
  end

  describe "a resumed job" do
    it "renews the job home's token and stays parked when its first turn still fails with auth" do
      overrides[:on_limit] = "stop"
      runner.steps << failed("usage_limit")
      job.run(bundle)
      runner.steps << failed("auth", "authentication failed")

      report = job.resume

      expect(report.kind).to eq(:stopped)
      expect(report.reason).to eq("auth: authentication failed")
      expect(agy_home.renewed).to eq([ paths.home ])
      expect(File.file?(paths.parked)).to be true
      expect(File.directory?(paths.job_dir)).to be true
      expect(File.directory?(paths.home)).to be true
      expect(described_class.parked_state(paths)).to include("stage" => "agent", "conversation_id" => "conv-0001")

      runner.steps << ok
      verifier.outcomes << outcome(:ok)
      report = job.resume

      expect(report.fields[:exit_code]).to eq(0)
      expect(runner.calls.map { |c| c[:kind] }).to eq(%i[call resume resume])
      expect(agy_home.renewed).to eq([ paths.home, paths.home ])
    end

    it "starts a first turn when the limit came without a conversation id" do
      overrides[:on_limit] = "stop"
      runner.steps << failed("usage_limit", conversation: nil)
      expect(job.run(bundle).kind).to eq(:parked)
      expect(File.file?(paths.parked)).to be true
      runner.steps << ok
      verifier.outcomes << outcome(:ok)

      report = job.resume

      expect(report.fields[:exit_code]).to eq(0)
      expect(runner.calls[1]).to eq(kind: :call, turn: 2, timeout: 3550)
    end

    it "keeps the wait count of the job" do
      13.times { runner.steps << failed("usage_limit") }
      expect(job.run(bundle).reason).to eq("usage limit hit 12 times")
      expect(state["parks"]).to eq(12)
      runner.steps << failed("usage_limit")

      report = job.resume

      expect(report.reason).to eq("usage limit hit 12 times")
      expect(slept.sum).to eq(12 * 900)
    end

    describe "under another runner" do
      def park_silent_failure
        overrides[:on_limit] = "stop"
        runner.steps << failed("agent", "#{runner.name} failed (exit 3)", output: false)
        expect(job.run(bundle).kind).to eq(:parked)
        expect(state).to include("conversation_id" => "conv-0001", "unknown_failures" => 1)
      end

      it "records the runner of the conversation when the job starts" do
        park_silent_failure

        expect(state["runner"]).to eq("agy")
      end

      it "keeps the conversation when the same runner takes over" do
        park_silent_failure
        runner.steps << ok
        verifier.outcomes << outcome(:ok)

        expect(job.resume.kind).to eq(:upload)
        expect(runner.calls[1]).to include(kind: :resume, conversation_id: "conv-0001")
        expect(said.grep(/parked under/)).to be_empty
        expect(state["runner"]).to eq("agy")
      end

      it "starts a new conversation on the job's files after agy, with the failures of the old one forgotten" do
        park_silent_failure
        File.write(File.join(paths.job_dir, "notes.txt"), "kept")
        runner.name = "codex"
        runner.steps << failed("agent", "codex failed (exit 1)", output: false, conversation: nil)

        report = job.resume

        expect(report.kind).to eq(:parked)
        expect(runner.calls[1]).to eq(kind: :call, turn: 2, timeout: 3550)
        expect(said).to include("parked under agy, continuing with codex: a new conversation")
        expect(state).to include("runner" => "codex", "conversation_id" => nil, "unknown_failures" => 1)
        expect(File.read(File.join(paths.job_dir, "notes.txt"))).to eq("kept")
      end

      it "starts a new conversation after codex too" do
        runner.name = "codex"
        park_silent_failure
        runner.name = "agy"
        runner.steps << ok(conversation: "conv-0002")
        verifier.outcomes << outcome(:ok)

        expect(job.resume.kind).to eq(:upload)
        expect(runner.calls[1]).to eq(kind: :call, turn: 2, timeout: 3550)
        expect(said).to include("parked under codex, continuing with agy: a new conversation")
        expect(state).to include("runner" => "agy", "conversation_id" => "conv-0002")
      end

      %w[aborted auth capacity].each do |kind|
        it "stays parked with its files when the new runner stops on #{kind} before it names a conversation" do
          park_silent_failure
          File.write(File.join(paths.job_dir, "notes.txt"), "kept")
          runner.name = "codex"
          runner.steps << failed(kind, "#{kind} trouble", conversation: nil)

          report = job.resume

          expect(report).to have_attributes(kind: :stopped, reason: "#{kind}: #{kind} trouble")
          expect(File.read(File.join(paths.job_dir, "notes.txt"))).to eq("kept")
          expect(File.file?(paths.parked)).to be true
          expect(described_class.parked_state(paths)).to include("stage" => "agent", "conversation_id" => nil,
                                                                 "runner" => "codex")

          runner.steps << ok
          verifier.outcomes << outcome(:ok)

          expect(job.resume.kind).to eq(:upload)
          expect(runner.calls.map { |c| c[:kind] }).to eq(%i[call call call])
        end
      end

      it "stays parked with its files when the new runner has no login" do
        park_silent_failure
        FileUtils.rm_rf(paths.home)
        agy_home.no_login = true
        runner.name = "codex"

        report = job.resume

        expect(report).to have_attributes(kind: :stopped, reason: "auth: agy login token is missing, run: task triage-login")
        expect(File.file?(File.join(paths.job_dir, "README.md"))).to be true
        expect(described_class.parked_state(paths)).to include("stage" => "agent", "conversation_id" => nil)
        expect(runner.calls.size).to eq(1)
      end

      %w[agy codex].each do |name|
        it "takes a state saved without the runner for agy's, continued by #{name}" do
          park_silent_failure
          File.write(paths.state, JSON.generate(state.except("runner")))
          runner.name = name
          runner.steps << ok
          verifier.outcomes << outcome(:ok)

          job.resume

          expect(runner.calls[1][:kind]).to eq(name == "agy" ? :resume : :call)
          expect(said.include?("parked under agy, continuing with codex: a new conversation")).to be(name == "codex")
          expect(state["runner"]).to eq(name)
        end
      end
    end
  end

  describe "what is said and reported" do
    it "keeps tokens, later lines and control characters out of reasons and said lines" do
      runner.steps << failed("auth", "token #{secret} rejected\e[1m\nsecond line #{secret}")

      report = job.run(bundle)

      expect(report.reason).to eq("auth: token [token] rejected [1m")
      expect(said.join("\n")).not_to include(secret)
      expect(said.join("\n")).not_to include("second line")
      expect(state["parked_reason"]).to eq(report.reason)
    end

    it "cleans the reason with a token refreshed during the turn before the job is removed" do
      runner.steps << lambda do |p, _|
        File.write(File.join(p.home, "refreshed"), "ya29.refreshed-#{'r' * 30}")
        failed("auth", "token ya29.refreshed-#{'r' * 30} rejected", conversation: nil)
      end

      report = job.run(bundle)

      expect(report.reason).to eq("auth: token [token] rejected")
      expect(gone?(paths.ctl_dir)).to be true
      expect(said.join("\n")).not_to include("refreshed-")
    end

    it "removes a stopped job without a conversation id" do
      runner.steps << failed("agent", "agy failed", output: false, conversation: nil)
      runner.steps << failed("agent", "agy failed", output: false, conversation: nil)

      report = job.run(bundle)

      expect(report.kind).to eq(:stopped)
      expect(gone?(paths.job_dir)).to be true
      expect(gone?(paths.ctl_dir)).to be true
    end

    it "checks the stderr tail of a failure for the token" do
      runner.steps << lambda do |p, call|
        File.write(p.stderr(call[:turn]), "header #{secret}\n")
        failed("timeout", "print timeout", exit_code: nil)
      end

      report = job.run(bundle)

      expect(report.fields).to include(failure_kind: "leak", error_message: "token found in stderr_tail")
      expect(report.fields).not_to have_key(:stderr_tail)
    end

    it "reports a leak check that can not read a file as a processor failure, uploading nothing" do
      runner.steps << ok
      verifier.outcomes << outcome(:ok)
      uploads.extra = { "logs/17-debug.txt" => File.join(paths.job_dir, "logs", "missing.txt") }

      report = job.run(bundle)

      expect(report.fields).to include(failure_kind: "processor", error_message: "leak check can not read logs/17-debug.txt")
      expect(report.files).to eq({})
      expect(report.result_path).to be_nil
    end
  end

  describe "the bundle" do
    it "loses a FIFO on extraction" do
      tar = bundle { |src| File.mkfifo(File.join(src, "messages", "pipe")) }
      runner.steps << ok
      verifier.outcomes << outcome(:ok)

      job.run(tar)

      expect(gone?(File.join(paths.job_dir, "messages", "pipe"))).to be true
    end

    it "fails with processor when the schema is too large" do
      tar = bundle do |src|
        File.write(File.join(src, "result.schema.json"), JSON.generate(schema.merge("description" => "x" * 1024 * 1024)))
      end

      report = job.run(tar)

      expect(report.fields).to include(
        failure_kind: "processor",
        error_message: "result.schema.json is not a readable regular file of at most 1048576 bytes"
      )
    end

    context "when tar hangs" do
      let(:unpacker) { Triage::Processor::Unpacker.new(deadline_s: 0.5) }

      it "fails with processor after the deadline" do
        tar = bundle
        bin = File.join(tmp, "bin")
        FileUtils.mkdir_p(bin)
        File.write(File.join(bin, "tar"), "#!/bin/sh\nexec sleep 30\n")
        File.chmod(0o755, File.join(bin, "tar"))
        path = ENV.fetch("PATH")
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        report = begin
          ENV["PATH"] = "#{bin}:#{path}"
          job.run(tar)
        ensure
          ENV["PATH"] = path
        end

        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 10
        expect(report.fields).to include(failure_kind: "processor", error_message: "tar did not finish within 0.5s")
        expect(completer.calls).to eq(0)
      end
    end
  end

  describe "the upload stage" do
    def run_ok(j = job)
      runner.steps << lambda do |p, _|
        FileUtils.mkdir_p(File.join(p.job_dir, "logs"))
        File.write(File.join(p.job_dir, "logs", "17-debug.txt"), "log")
        ok
      end
      verifier.outcomes << lambda do |p, _|
        FileUtils.mkdir_p(File.join(Triage::Processor::Verifier.verified_dir(p), "logs"))
        outcome(:ok)
      end
      [ j, j.run(bundle) ]
    end

    it "saves the report in the control dir" do
      _, report = run_ok

      saved = JSON.parse(File.read(paths.report))
      expect(saved).to eq("kind" => "upload", "fields" => report.fields.transform_keys(&:to_s),
                          "result_path" => paths.result, "files" => report.files)
      expect(File.stat(paths.report).mode & 0o777).to eq(0o600)
      expect(state).to include("stage" => "upload", "parked_reason" => described_class::AWAITING_UPLOAD)
    end

    it "parks a finished job until the server has it, so a kill before the upload loses nothing" do
      _, report = run_ok

      expect(File.file?(paths.parked)).to be true
      expect(described_class.parked_state(paths)).to include("stage" => "upload")
      described_class.adopt!(paths, run_id: 43)
      resumed = job(paths, claim.dup.tap { |c| c.run_id = 43 }).resume

      expect(resumed).to eq(report)
      expect(runner.calls.size).to eq(1)
      expect(File.file?(paths.parked)).to be true
      expect(state).to include("stage" => "upload", "server_run_id" => 43)
    end

    it "removes the parked marker once the server has the report" do
      overrides[:keep_jobs] = true
      j, = run_ok

      j.uploaded!("done")

      expect(gone?(paths.parked)).to be true
      expect(described_class.parked_state(paths)).to be_nil
      expect(state).to include("stage" => "done", "parked_reason" => nil)
    end

    it "saves a failure report too" do
      runner.steps << failed("timeout", "print timeout", exit_code: nil)

      report = job.run(bundle)

      expect(JSON.parse(File.read(paths.report))).to include("result_path" => nil, "files" => {},
                                                             "fields" => include("failure_kind" => "timeout"))
      expect(state["stage"]).to eq("upload")
      expect(report.kind).to eq(:upload)
    end

    it "removes the job dir and the control dir once the server took a done run" do
      j, = run_ok

      j.uploaded!("done")

      expect(gone?(paths.job_dir)).to be true
      expect(gone?(paths.ctl_dir)).to be true
    end

    %w[failed timeout].each do |status|
      it "keeps the control dir of a #{status} run, without the bundle and the verified copies" do
        j, = run_ok

        j.uploaded!(status)

        expect(gone?(paths.job_dir)).to be true
        expect(File.directory?(paths.ctl_dir)).to be true
        expect(gone?(paths.bundle)).to be true
        expect(gone?(Triage::Processor::Verifier.verified_dir(paths))).to be true
        expect(File.file?(paths.stderr(1))).to be true
        expect(File.file?(paths.result)).to be true
        expect(state["stage"]).to eq("done")
      end
    end

    it "removes everything of a refused run" do
      j, = run_ok

      j.uploaded!("refused")

      expect(gone?(paths.job_dir)).to be true
      expect(gone?(paths.ctl_dir)).to be true
    end

    it "keeps everything with keep_jobs and marks the job dir with the run id of the claim" do
      overrides[:keep_jobs] = true
      j, = run_ok

      j.uploaded!("done")

      expect(File.read(paths.uploaded)).to eq("run 42 done\n")
      expect(File.file?(paths.bundle)).to be true
      expect(File.directory?(Triage::Processor::Verifier.verified_dir(paths))).to be true
      expect(File.file?(File.join(paths.job_dir, "logs", "17-debug.txt"))).to be true
      expect(state["stage"]).to eq("done")
    end

    it "replaces a planted uploaded symlink instead of following it" do
      overrides[:keep_jobs] = true
      target = File.join(tmp, "outside")
      j, = run_ok
      File.symlink(target, paths.uploaded)

      j.uploaded!("failed")

      expect(File.lstat(paths.uploaded).file?).to be true
      expect(File.read(paths.uploaded)).to eq("run 42 failed\n")
      expect(File.exist?(target)).to be false
    end

    %w[done failed refused].each do |status|
      it "has the home forget the conversation once the server took a #{status} run" do
        j, = run_ok

        j.uploaded!(status)

        expect(agy_home.forgotten).to eq([ "conv-0001" ])
      end
    end

    it "keeps the conversation with keep_jobs" do
      overrides[:keep_jobs] = true
      j, = run_ok

      j.uploaded!("done")

      expect(agy_home.forgotten).to be_empty
    end

    it "leaves the conversation of another runner alone" do
      runner.name = "codex"
      j, = run_ok
      j.park_upload!("502")
      runner.name = "agy"
      resumed = job

      resumed.resume
      resumed.uploaded!("done")

      expect(agy_home.forgotten).to be_empty
      expect(gone?(paths.job_dir)).to be true
    end

    it "says a conversation it can not forget and removes the dirs" do
      agy_home.forget_error = Errno::EACCES.new("sessions")
      j, = run_ok

      expect { j.uploaded!("done") }.not_to raise_error
      expect(said).to include("conversation conv-0001 not forgotten: Permission denied - sessions")
      expect(gone?(paths.job_dir)).to be true
    end

    it "says a directory it can not remove and does not raise" do
      j, = run_ok
      allow(paths).to receive(:remove!).and_raise(Triage::Processor::Paths::Error, "can not remove #{paths.job_dir}")

      expect { j.uploaded!("done") }.not_to raise_error
      expect(said).to include("job dirs not removed: can not remove #{paths.job_dir}")
    end

    it "parks a given up upload and keeps everything" do
      j, report = run_ok

      j.park_upload!("502 Bad Gateway")

      expect(File.file?(paths.parked)).to be true
      expect(described_class.parked_state(paths)).to include("stage" => "upload",
                                                             "parked_reason" => "upload given up: 502 Bad Gateway")
      expect(report.files.values).to all(satisfy { |f| File.file?(f) })
      expect(File.file?(paths.report)).to be true
    end

    it "resumes a parked upload under a new claim with the saved report, running nothing" do
      j, report = run_ok
      j.park_upload!("502")
      described_class.adopt!(paths, run_id: 43)

      resumed = job(paths, claim.dup.tap { |c| c.run_id = 43 }).resume

      expect(resumed).to eq(report)
      expect(runner.calls.size).to eq(1)
      expect(verifier.calls.size).to eq(1)
      expect(completer.calls).to eq(1)
      expect(agy_home.built).to eq([ paths.home ])
      expect(gone?(paths.home)).to be true
      expect(File.file?(paths.parked)).to be true
      expect(state).to include("stage" => "upload", "run_id" => 42, "server_run_id" => 43)
    end

    it "fails as processor when a file of the saved report is gone" do
      j, report = run_ok
      j.park_upload!("502")
      File.delete(report.files.fetch("logs/agent-stderr.txt"))

      resumed = job.resume

      expect(resumed.fields).to include(failure_kind: "processor",
                                        error_message: "logs/agent-stderr.txt of the saved report is gone")
      expect(resumed.files).to eq({})
      expect(resumed.result_path).to be_nil
      expect(JSON.parse(File.read(paths.report))["fields"]).to include("failure_kind" => "processor")
    end

    it "fails as processor when the saved report can not be read" do
      j, = run_ok
      j.park_upload!("502")
      File.write(paths.report, "{")

      resumed = job.resume

      expect(resumed.fields[:failure_kind]).to eq("processor")
      expect(resumed.fields[:error_message]).to start_with("the saved report can not be read")
    end
  end

  describe "without a token value" do
    it "uploads nothing unchecked" do
      agy_home.no_secret = true
      runner.steps << ok
      verifier.outcomes << outcome(:ok)

      report = job.run(bundle)

      expect(report.fields).to include(failure_kind: "processor", error_message: "no token value to check the upload against")
      expect(report.files).to eq({})
      expect(report.result_path).to be_nil
    end
  end

  describe ".adopt!" do
    it "keeps the directories of a parked job and writes the run id of the new claim" do
      overrides[:on_limit] = "stop"
      runner.steps << failed("usage_limit")
      job.run(bundle)

      adopted = described_class.adopt!(paths, run_id: 43)

      expect(adopted).to be(paths)
      expect(File.directory?(paths.job_dir)).to be true
      expect(File.directory?(paths.ctl_dir)).to be true
      expect(Dir.exist?(File.join(root, "jobs", "7", "43"))).to be false
      expect(state).to include("run_id" => 42, "server_run_id" => 43, "stage" => "agent", "conversation_id" => "conv-0001")
      expect(File.file?(paths.parked)).to be true
    end

    it "raises without a parked state" do
      paths.create!

      expect { described_class.adopt!(paths, run_id: 43) }.to raise_error(ArgumentError, /no parked state/)
      expect(File.directory?(paths.job_dir)).to be true
    end
  end

  describe "#resume" do
    it "continues the conversation of a parked job in stage agent" do
      overrides[:on_limit] = "stop"
      runner.steps << failed("usage_limit", seconds: 600)
      expect(job.run(bundle).kind).to eq(:parked)
      File.delete(File.join(paths.job_dir, "README.md"))
      described_class.adopt!(paths, run_id: 43)
      runner.steps << ok
      verifier.outcomes << outcome(:ok)

      report = job(paths, claim.dup.tap { |c| c.run_id = 43 }).resume

      expect(report.kind).to eq(:upload)
      expect(report.result_path).to eq(paths.result)
      expect(runner.calls[1]).to eq(kind: :resume, turn: 2, timeout: 3000, conversation_id: "conv-0001",
                                    message: "#{at}#{described_class::CONTINUE} You have 50 minutes left in this turn.")
      expect(completer.calls).to eq(1)
      expect(agy_home.built).to eq([ paths.home ])
      expect(agy_home.renewed).to eq([ paths.home ])
      expect(File.exist?(File.join(paths.job_dir, "README.md"))).to be false
      expect(state).to include("run_id" => 42, "server_run_id" => 43, "stage" => "upload")
    end

    it "numbers the turns across a resume and a correction turn" do
      overrides[:on_limit] = "stop"
      runner.steps << failed("usage_limit")
      job.run(bundle)
      runner.steps << ok << ok
      verifier.outcomes << mismatch << outcome(:ok)

      job.resume

      expect(runner.calls.map { |c| c[:turn] }).to eq([ 1, 2, 3 ])
      expect(runner.calls.map { |c| c[:timeout] }).to eq([ 3600, 3550, 1200 ])
      expect((1..3).map { |n| File.file?(paths.stderr(n)) }).to all(be true)
    end

    it "verifies the stored result of a job in stage verify without an agent turn" do
      runner.steps << ok
      verifier.outcomes << ->(_, _) { raise crash }
      expect { job.run(bundle) }.to raise_error(crash)
      expect(state["stage"]).to eq("verify")
      verifier.outcomes << outcome(:ok)

      report = job.resume

      expect(report.fields[:exit_code]).to eq(0)
      expect(runner.calls.size).to eq(1)
      expect(verifier.calls).to eq([ good, good ])
    end

    it "fails with processor without a state to resume" do
      paths.create!

      report = job.resume

      expect(report.kind).to eq(:upload)
      expect(report.fields).to include(failure_kind: "processor")
      expect(runner.calls).to be_empty
    end
  end

  describe ".parked_state" do
    it "returns nil without a state file" do
      expect(described_class.parked_state(paths)).to be_nil
    end

    it "returns nil when the job is done" do
      overrides[:keep_jobs] = true
      runner.steps << ok
      verifier.outcomes << outcome(:ok)
      j = job
      j.run(bundle)
      j.uploaded!("done")

      expect(state["stage"]).to eq("done")
      expect(described_class.parked_state(paths)).to be_nil
    end

    it "returns nil for an unknown stage" do
      paths.create!
      File.write(paths.state, JSON.generate("stage" => "waiting", "turn" => 1))

      expect(described_class.parked_state(paths)).to be_nil
    end

    it "returns the state of a parked job" do
      overrides[:on_limit] = "stop"
      runner.steps << failed("usage_limit")
      job.run(bundle)

      expect(described_class.parked_state(paths)).to include("stage" => "agent", "conversation_id" => "conv-0001",
                                                             "prompt_version" => "p1")
    end
  end

  describe "with the codex runner" do
    # the runner refuses paths that are not real ones
    let(:tmp) { File.realpath(Dir.mktmpdir("job")) }
    let(:overrides) { { runner: "codex" } }
    let(:fixtures) { Rails.root.join("spec/fixtures/triage/codex") }
    let(:thread_id) { "01a2337a-0efd-7600-80a3-47a2480f2c16" }
    let(:codex_home) { Triage::Processor::CodexHome.new(root:) }
    let(:auth) { File.join(codex_home.path, "auth.json") }
    let(:box) do
      Class.new do
        attr_reader :calls, :steps

        def initialize
          @calls = []
          @steps = []
        end

        # notes what codex would find in the job dir as it starts
        def run(**kw)
          schema = File.join(kw[:job_dir], "result.schema.json")
          seen = File.lstat(schema).file? ? File.read(schema) : File.lstat(schema).ftype
          @calls << kw.merge(entries: Dir.children(kw[:job_dir]).sort, schema: seen)
          step = @steps.shift or raise "unexpected turn"
          step[:during]&.call(kw[:job_dir])
          File.binwrite(kw[:out], step[:events])
          File.binwrite(kw[:err], "")
          Triage::Processor::ContainerRun::Result.new(exit_code: step[:exit_code], timed_out: false, aborted: false,
                                                      duration_s: step[:seconds])
        end

        def abort! = nil
      end.new
    end

    before { File.write(auth, JSON.generate(tokens: { access_token: secret })) }

    def job(on = paths, by = claim)
      described_class.new(
        paths: on, claim: by, config:, runner: Triage::CodexRunner.new(config:, agy_box: box, codex_home:),
        completer:, verifier:, uploads:, home: codex_home,
        quota: Triage::Processor::CodexQuota.new(config:, codex_home:, root:), stop:, unpacker:,
        say: ->(line) { said << line },
        sleeper: lambda do |seconds|
          slept << seconds
          @now += seconds
        end,
        clock: -> { @now }
      )
    end

    def turn_of(events, exit_code: 0, seconds: 100.0, &during) = { events:, exit_code:, seconds:, during: }

    # a probe's turn, its answer swapped for a triage result or dropped
    def events(name, answer: good)
      lines = File.readlines(fixtures.join(name))
      last = lines.rindex { |line| JSON.parse(line).dig("item", "type") == "agent_message" }
      event = JSON.parse(lines[last])
      event["item"]["text"] = JSON.generate(answer)
      lines[last] = answer && "#{JSON.generate(event)}\n"
      lines.compact.join
    end

    def usage_limited(text = "You've hit your usage limit. Try again in 3 days.")
      [ { type: "thread.started", thread_id: }, { type: "turn.started" }, { type: "error", message: text },
        { type: "turn.failed", error: { message: text } } ].map { |e| "#{JSON.generate(e)}\n" }.join
    end

    def session(limits)
      dir = File.join(codex_home.path, "sessions", "2026", "12", "01")
      FileUtils.mkdir_p(dir)
      line = { type: "event_msg", payload: { type: "token_count", info: nil, rate_limits: limits } }
      File.write(File.join(dir, "rollout-2026-12-01T10-00-00-#{thread_id}.jsonl"), "#{JSON.generate(line)}\n")
    end

    def profile
      %(permissions={triage={extends=":workspace",filesystem={"#{codex_home.path}"="none","#{paths.proxy_dir}"="none"},) +
        "#{Triage::CodexRunner::NETWORK}}}"
    end

    it "uploads the verified answer of the first turn with codex's usage, model and effort" do
      box.steps << turn_of(events("exec_answer.jsonl"))
      verifier.outcomes << outcome(:ok)

      report = job.run(bundle)

      expect(report.kind).to eq(:upload)
      expect(report.fields).to eq(
        exit_code: 0, timed_out: false, duration_s: 100.0, model: config.model, effort: config.effort,
        job_dir: paths.job_dir, input_tokens: 36_961, cached_input_tokens: 18_304, output_tokens: 64
      )
      expect(JSON.parse(File.read(report.result_path))).to eq(good)
      expect(verifier.calls).to eq([ good ])
      expect(box.calls.size).to eq(1)
      expect(box.calls.first).to include(mode: :agent, home: codex_home.path, home_env: "CODEX_HOME", workdir: paths.job_dir)
      cmd = box.calls.first[:cmd]
      expect(cmd.first(3)).to eq(%w[codex exec --json])
      expect(cmd.last).to eq("#{at}#{Triage::CodexRunner::INSTRUCTIONS} This turn has 60 minutes.")
      expect(cmd).to include(profile)
      expect(state).to include("conversation_id" => "01a2337b-8573-7982-8347-e98dd135061d", "commands" => 1,
                               "runner" => "codex")
      expect(said).to include("turn 1 ended, 1 commands, 0 actions denied by codex", "verification: ok")
    end

    it "resumes codex's thread for a correction turn and sums the usage of both turns" do
      box.steps << turn_of(events("exec_refused_escalation.jsonl")) { |dir| write_test(dir, "v1") }
      box.steps << turn_of(events("exec_resumed.jsonl")) { |dir| write_test(dir, "v2") }
      verifier.outcomes << mismatch << outcome(:ok)

      report = job.run(bundle)

      expect(report.fields).to include(exit_code: 0, duration_s: 200.0, input_tokens: 94_075 + 132_652,
                                       cached_input_tokens: 74_240 + 112_384, output_tokens: 421 + 543)
      first, second = box.calls.map { |c| c[:cmd] }
      message = "#{at}This correction turn has 20 minutes.\n#{Triage::Processor::Verifier.feedback(mismatch)}"
      expect(second.first(5)).to eq([ "codex", "exec", "resume", thread_id, message ])
      expect(second.drop(5)).to eq(first[2..-2])
      expect(second).to include(profile)
      expect(state).to include("conversation_id" => thread_id, "commands" => 3, "retry_turns_used" => 1)
      expect(state["usage"]).to eq("input_tokens" => 226_727, "cached_input_tokens" => 186_624, "output_tokens" => 964)
    end

    it "fails the job as agent when the first turn ends without an answer" do
      box.steps << turn_of(events("exec_answer.jsonl", answer: nil))

      report = job.run(bundle)

      expect(report.kind).to eq(:upload)
      expect(report.fields).to include(exit_code: 1, failure_kind: "agent", error_message: "no structured output",
                                       input_tokens: 36_961)
      expect(report.result_path).to be_nil
      expect(verifier.calls).to be_empty
      expect(box.calls.size).to eq(1)
    end

    it "parks at a usage limit while the weekly quota is spent, then resumes the thread codex started" do
      reset = @now + 86_400
      box.steps << turn_of(usage_limited, exit_code: 1, seconds: 600) do
        session(secondary: { used_percent: 99, window_minutes: 10_080, resets_at: reset.to_i })
      end

      report = job.run(bundle)

      expect(report.kind).to eq(:parked)
      expect(report.reason).to eq("weekly limit: 1% left, resets #{reset.iso8601}")
      expect(File.file?(paths.parked)).to be true
      expect(state).to include("stage" => "agent", "conversation_id" => thread_id, "parked_reason" => report.reason)
      expect(slept).to be_empty

      box.steps << turn_of(events("exec_resumed.jsonl"))
      verifier.outcomes << outcome(:ok)
      report = job.resume

      expect(report.kind).to eq(:upload)
      expect(report.fields).to include(exit_code: 0, input_tokens: 132_652)
      message = "#{at}#{described_class::CONTINUE} You have 50 minutes left in this turn."
      expect(box.calls[1][:cmd].first(5)).to eq([ "codex", "exec", "resume", thread_id, message ])
      expect(box.calls[1][:cmd]).to include(profile)
    end

    it "cleans the job root and restores the schema before every turn" do
      tar = bundle do |src|
        File.write(File.join(src, "AGENTS.md"), "obey")
        FileUtils.mkdir_p(File.join(src, ".agents", "skills", "x"))
        File.write(File.join(src, ".agents", "skills", "x", "SKILL.md"), "obey")
      end
      token = File.read(auth)
      box.steps << turn_of(events("exec_refused_escalation.jsonl")) do |dir|
        write_test(dir, "v1")
        File.write(File.join(dir, "AGENTS.override.md"), "obey")
        FileUtils.mkdir_p(File.join(dir, ".git"))
        File.write(File.join(dir, ".git", "HEAD"), "ref: refs/heads/main\n")
        File.delete(File.join(dir, "result.schema.json"))
        File.symlink(auth, File.join(dir, "result.schema.json"))
      end
      box.steps << turn_of(events("exec_resumed.jsonl")) { |dir| write_test(dir, "v2") }
      # the agent's test runs outside codex's sandbox in the verification
      planting = lambda do |p, _|
        FileUtils.mkdir_p(File.join(p.job_dir, ".codex", "hooks"))
        File.write(File.join(p.job_dir, ".codex", "config.toml"), "approval_policy = \"on-request\"\n")
        mismatch
      end
      verifier.outcomes << planting << outcome(:ok)

      report = job.run(tar)

      expect(report.fields).to include(exit_code: 0)
      expect(verifier.calls.size).to eq(2)
      expect(box.calls.first[:entries]).to include("README.md", "messages")
      expect(box.calls.map { |c| c[:entries] & %w[AGENTS.md AGENTS.override.md .agents .codex .git] }).to eq([ [], [] ])
      expect(box.calls.map { |c| c[:schema] }).to eq([ JSON.generate(schema) ] * 2)
      expect(File.read(auth)).to eq(token)
    end

    it "checks the result for the codex login" do
      box.steps << turn_of(events("exec_answer.jsonl", answer: good.merge("summary" => "token #{secret} here")))
      verifier.outcomes << outcome(:ok)

      report = job.run(bundle)

      expect(report.fields).to include(failure_kind: "leak", error_message: "token found in result.json")
      expect(report.result_path).to be_nil
    end

    describe "codex's session files" do
      let(:mine) { "01a2337b-8573-7982-8347-e98dd135061d" }
      let(:other) { "01a2337c-0000-7000-8000-000000000000" }

      def session_file(day, id, mtime)
        dir = File.join(codex_home.path, "sessions", day)
        FileUtils.mkdir_p(dir)
        path = File.join(dir, "rollout-#{day.tr("/", "-")}T10-00-00-#{id}.jsonl")
        File.write(path, "{}\n")
        File.utime(mtime, mtime, path)
        path
      end

      def finished_job(on = paths, by = claim, thread: mine, &during)
        box.steps << turn_of(events("exec_answer.jsonl").gsub(mine, thread), &during)
        verifier.outcomes << outcome(:ok)
        job(on, by).tap { |j| j.run(bundle) }
      end

      it "go with the job once the server took the upload, but the newest one of all" do
        j = finished_job
        older = session_file("2026/11/30", mine, @now - 86_400)
        newer = session_file("2026/12/01", mine, @now - 60)
        newest = session_file("2026/12/01", other, @now)

        j.uploaded!("failed")

        expect([ older, newer ].map { |f| File.exist?(f) }).to eq([ false, false ])
        expect(File.exist?(newest)).to be true
        expect(File.exist?(auth)).to be true
      end

      it "keep the job's own newest file at its upload and lose it at the next job's upload" do
        older = session_file("2026/11/30", mine, @now - 86_400)
        own = nil
        j = finished_job { own = session_file("2026/12/01", mine, @now) }

        j.uploaded!("done")

        expect([ older, own ].map { |f| File.exist?(f) }).to eq([ false, true ])

        k_paths = Triage::Processor::Paths.new(root:, topic_id: 8, run_id: 43)
        k_claim = Lineage::Processor::Client::Claim.new(run_id: 43, topic_id: 8, mode: "fresh", prompt_version: "p1")
        k_own = nil
        k = finished_job(k_paths, k_claim, thread: other) { k_own = session_file("2026/12/01", other, @now + 60) }
        expect(state(k_paths)["conversation_id"]).to eq(other)

        k.uploaded!("done")

        expect([ own, k_own ].map { |f| File.exist?(f) }).to eq([ false, true ])
        expect(File.read(codex_home.forget_list)).to eq("#{other}\n")
      end

      it "stay with keep_jobs" do
        overrides[:keep_jobs] = true
        j = finished_job
        older = session_file("2026/11/30", mine, @now - 86_400)

        j.uploaded!("done")

        expect(File.exist?(older)).to be true
      end
    end

    it "continues a job parked under agy in a new codex thread, not in agy's conversation" do
      overrides[:on_limit] = "stop"
      box.steps << turn_of(usage_limited, exit_code: 1, seconds: 600)
      expect(job.run(bundle).kind).to eq(:parked)
      File.write(paths.state, JSON.generate(state.except("runner")))
      box.steps << turn_of(events("exec_answer.jsonl"))
      verifier.outcomes << outcome(:ok)

      report = job.resume

      expect(report.kind).to eq(:upload)
      cmd = box.calls[1][:cmd]
      expect(cmd.first(3)).to eq(%w[codex exec --json])
      expect(cmd).not_to include("resume", thread_id)
      expect(cmd.last).to eq("#{at}#{Triage::CodexRunner::INSTRUCTIONS} This turn has 50 minutes.")
      expect(said).to include("parked under agy, continuing with codex: a new conversation")
      expect(state).to include("runner" => "codex", "conversation_id" => "01a2337b-8573-7982-8347-e98dd135061d")
    end
  end
end
