require "rails_helper"
require "tmpdir"

RSpec.describe Triage::Processor::Job, "with a real runner" do
  # name -> the home's class, its login, a token of it, the runner's class, the fixtures of a first and a resumed turn
  # with their conversation and usage
  runners = {
    "codex" => {
      home: Triage::Processor::CodexHome, login: "auth.json", token: "ey#{'t0k3n' * 8}",
      credentials: ->(token) { { tokens: { access_token: token } } }, runner: Triage::CodexRunner,
      first: "codex/exec_refused_escalation.jsonl", resumed: "codex/exec_resumed.jsonl",
      conversation: "01a2337a-0efd-7600-80a3-47a2480f2c16",
      usage: [ 94_075, 74_240, 421 ], sum: [ 94_075 + 132_652, 74_240 + 112_384, 421 + 543 ]
    },
    "claude" => {
      home: Triage::Processor::ClaudeHome, login: ".credentials.json", token: "sk-ant-ort01-#{'r3fr3sh' * 6}",
      credentials: ->(token) { { claudeAiOauth: { accessToken: "sk-ant-oat01-#{'acc3ss' * 6}", refreshToken: token } } },
      runner: Triage::ClaudeRunner, first: "claude/answer.jsonl", resumed: "claude/resumed.jsonl",
      conversation: "b31662a1-2450-4fb3-a1f7-e33e0940efa2",
      usage: [ 24_510, 11_856, 1325 ], sum: [ 38_173, 24_504, 1788 ]
    }
  }

  runners.each do |name, data|
    context "with #{name}" do
      let(:cli) { data }
      let(:tmp) { File.realpath(Dir.mktmpdir("job-runner")) }
      let(:root) { File.join(tmp, "root") }
      let(:paths) { Triage::Processor::Paths.new(root:, topic_id: 7, run_id: 42) }
      let(:claim) { Lineage::Processor::Client::Claim.new(run_id: 42, topic_id: 7, mode: "fresh", prompt_version: "p1") }
      let(:config) do
        base = Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, runner: name)
        values = Triage::Processor::Config::CHECKS.keys.reject { |k| k == :model }.to_h { |k| [ k, base.public_send(k) ] }
        Triage::Processor::Config.new(values.merge(turn_timeout_s: 3600, retry_turns: 1, retry_timeout_s: 1200,
                                                   on_limit: "stop"))
      end
      let(:home) { cli[:home].new(root:) }
      let(:box) { TriageFakes::Box.new }
      let(:verifier) { TriageFakes::Verifier.new }
      let(:schema) { JSON.parse(Rails.root.join("config/triage/result.schema.json").read) }

      before do
        File.write(File.join(home.path, cli[:login]), JSON.generate(cli[:credentials].call(cli[:token])))
        @now = Time.utc(2026, 12, 1, 10)
      end

      after { FileUtils.rm_rf(tmp) }

      def job
        described_class.new(
          paths:, claim:, config:, runner: cli[:runner].new(config:, box:, home:), completer: TriageFakes::Completer.new,
          verifier:, uploads: TriageFakes::Uploads.new, home:, quota: TriageFakes::Quota.new, stop:,
          say: ->(_) { }, sleeper: ->(seconds) { @now += seconds }, clock: -> { @now }
        )
      end

      def stop = @stop ||= Lineage::Processor::StopFlag.new

      def bundle
        src = File.join(tmp, "src")
        FileUtils.mkdir_p(File.join(src, "messages"))
        File.write(File.join(src, "result.schema.json"), JSON.generate(schema))
        tar = File.join(tmp, "bundle.tar.gz")
        system("tar", "-czf", tar, "-C", src, ".", exception: true)
        tar
      end

      # the fixture's turn with its answer swapped for a triage result
      def answering(file, answer = triage_result)
        lines = File.readlines(Rails.root.join("spec/fixtures/triage", file))
        last = lines.rindex { |line| JSON.parse(line).dig("item", "type") == "agent_message" }
        lines.each_with_index.map do |line, i|
          data = JSON.parse(line)
          data["item"]["text"] = JSON.generate(answer) if i == last
          data["structured_output"] = answer if data["structured_output"].is_a?(Hash)
          "#{JSON.generate(data)}\n"
        end.join
      end

      def outcome(status, mismatches: [])
        Triage::Processor::Verifier::Outcome.new(status:, message: nil, matrix: nil, mismatches:, unknown: [],
                                                 points: nil, bisect: nil)
      end

      def write_test(dir, body)
        FileUtils.mkdir_p(File.join(dir, "test"))
        File.write(File.join(dir, "test", "test.json"), body)
      end

      def state = JSON.parse(File.read(paths.state))

      it "uploads the first turn's answer with its usage, model and effort" do
        box.push(answering(cli[:first]))
        verifier.outcomes << outcome(:ok)

        report = job.run(bundle)

        expect(report.kind).to eq(:upload)
        expect(report.fields).to include(exit_code: 0, model: config.model, effort: config.effort,
                                         **%i[input_tokens cached_input_tokens output_tokens].zip(cli[:usage]).to_h)
        expect(report.fields).not_to have_key(:failure_kind)
        expect(JSON.parse(File.read(report.result_path))).to eq(triage_result)
        expect(state).to include("runner" => name, "conversation_id" => cli[:conversation])
        expect(box.calls.sole[:cmd]).not_to include(cli[:conversation])
      end

      it "resumes the conversation in a correction turn and sums the usage of both turns" do
        box.push(->(kw) { write_test(kw[:job_dir], "v1") && answering(cli[:first]) },
                 ->(kw) { write_test(kw[:job_dir], "v2") && answering(cli[:resumed]) })
        mismatch = outcome(:mismatch, mismatches: [ { "target" => "17/debug", "declared" => "fail", "actual" => "pass" } ])
        verifier.outcomes << mismatch << outcome(:ok)

        report = job.run(bundle)

        expect(report.fields).to include(exit_code: 0, **%i[input_tokens cached_input_tokens output_tokens].zip(cli[:sum]).to_h)
        expect(box.calls.last[:cmd]).to include(cli[:conversation], a_string_including("This correction turn has 20 minutes."))
        expect(state).to include("conversation_id" => cli[:conversation], "turn" => 2, "retry_turns_used" => 1)
      end

      it "withholds an answer that holds a token of the login as a leak" do
        box.push(answering(cli[:first], triage_result("summary" => "token #{cli[:token]} here")))
        verifier.outcomes << outcome(:ok)

        report = job.run(bundle)

        expect(report.fields).to include(exit_code: 1, failure_kind: "leak", error_message: "token found in result.json")
        expect(report.fields.values.join).not_to include(cli[:token])
        expect([ report.files, report.result_path ]).to eq([ {}, nil ])
      end
    end
  end
end
