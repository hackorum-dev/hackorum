require "rails_helper"

RSpec.describe Triage::ClaudeRunner do
  let(:fixtures) { Rails.root.join("spec/fixtures/triage/claude") }
  let(:root) { File.realpath(Dir.mktmpdir) }
  let(:paths) { Triage::Processor::Paths.new(root:, topic_id: "t1", run_id: "r1").create! }
  let(:config) { Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, runner: "claude") }
  let(:claude_home) { Triage::Processor::ClaudeHome.new(root:) }
  let(:schema) do
    JSON.generate("$schema" => "http://json-schema.org/draft-07/schema#", "type" => "object",
                  "required" => [ "summary" ], "properties" => { "summary" => { "type" => "string" } })
  end
  let(:box) { double("box") }
  let(:runner) { described_class.new(config:, agy_box: box, claude_home:) }
  let(:session) { "b31662a1-2450-4fb3-a1f7-e33e0940efa2" }

  before { File.write(Triage::Processor::Unpacker.schema_copy(paths), schema) }

  after { FileUtils.rm_rf(root) }

  def event(type, **fields) = "#{JSON.generate({ type:, **fields })}\n"

  def assistant(content, id: "msg_1", usage: nil, **extra)
    message = { id:, role: "assistant", content: }
    message[:usage] = usage if usage
    message.merge!(extra.delete(:message) || {})
    event("assistant", message:, **extra)
  end

  def parse_text(*events)
    path = File.join(root, "events.jsonl")
    File.binwrite(path, events.join)
    described_class.parse(path)
  end

  def parse_fixture(name) = described_class.parse(fixtures.join("#{name}.jsonl").to_s)

  describe "#command" do
    let(:argument) { "hello" }
    let(:cmd) { runner.command(paths, argument) }

    def option(cmd, name) = cmd[cmd.index(name) + 1]

    it "builds the claude call" do
      expect(cmd).to eq([
        "env", *Triage::Processor::ClaudeHome::CLI_ENV, "claude", "-p", "--output-format", "stream-json", "--verbose",
        "--model", "claude-opus-5-5", "--effort", "high", "--setting-sources", "", "--strict-mcp-config",
        "--disable-slash-commands", "--tools", "Bash,Read,Write,Edit,Glob,Grep", "--permission-mode", "acceptEdits",
        "--json-schema", option(cmd, "--json-schema"), "--settings", option(cmd, "--settings"), "--", "hello"
      ])
    end

    it "resumes a session" do
      resumed = runner.command(paths, argument, conversation_id: session)
      expect(resumed).to eq(cmd.insert(-3, "--resume", session))
    end

    it "refuses a bad conversation id" do
      expect { runner.command(paths, argument, conversation_id: "--x") }.to raise_error(ArgumentError)
    end

    it "passes the schema copy without $schema" do
      expect(JSON.parse(option(cmd, "--json-schema")))
        .to eq("type" => "object", "required" => [ "summary" ], "properties" => { "summary" => { "type" => "string" } })
      expect(described_class.schema_argument(paths)).to eq(option(cmd, "--json-schema"))
    end

    it "passes the settings for the real home and proxy dir" do
      home = claude_home.path
      proxy = paths.proxy_dir
      trees = %w[repo.git src build inst].map { |d| File.join(root, d) }
      expect(JSON.parse(option(cmd, "--settings"))).to eq(
        "crossSessionMessaging" => false,
        "permissions" => {
          "allow" => [ "Bash", *trees.map { |t| "Read(/#{t}/**)" } ],
          "deny" => [ "Read(/#{home}/**)", "Edit(/#{home}/**)", "Read(/#{proxy}/**)", "Edit(/#{proxy}/**)" ]
        },
        "sandbox" => {
          "enabled" => true, "failIfUnavailable" => true, "autoAllowBashIfSandboxed" => true,
          "allowUnsandboxedCommands" => false,
          "network" => { "allowedDomains" => [], "allowAllUnixSockets" => true },
          "filesystem" => { "denyRead" => [ home, proxy, "/tmp/cc-socks" ] },
          "credentials" => { "envVars" => [
            { "name" => "CLAUDE_CODE_MESSAGING_TOKEN", "mode" => "deny" },
            { "name" => "CLAUDE_CODE_MESSAGING_SOCKET", "mode" => "deny" }
          ] }
        }
      )
    end

    it "never asks for the dangerous options" do
      forbidden = %w[--dangerously --bare --add-dir --fallback-model --session-id bypassPermissions]
      expect(cmd.select { |a| forbidden.any? { |f| a.start_with?(f) } }).to be_empty
      expect(option(cmd, "--settings")).not_to include("refusalFallbackModel")
    end

    it "refuses a home that is a link" do
      link = File.join(root, "home-link")
      File.symlink(claude_home.path, link)
      stub = instance_double(Triage::Processor::ClaudeHome, path: link)
      expect { described_class.new(config:, agy_box: box, claude_home: stub).command(paths, argument) }
        .to raise_error(ArgumentError, /real path/)
    end
  end

  describe ".settings" do
    let(:trees) { [ "/r/src", "/r/inst" ] }

    it "has the sandbox and permission rules" do
      settings = described_class.settings(hidden: [ "/h", "/p" ], trees:)
      expect(settings["permissions"]["allow"]).to eq([ "Bash", "Read(//r/src/**)", "Read(//r/inst/**)" ])
      expect(settings["sandbox"]["filesystem"]).to eq("denyRead" => [ "/h", "/p", "/tmp/cc-socks" ])
      expect(settings["sandbox"]).to include("enabled" => true, "failIfUnavailable" => true,
                                             "allowUnsandboxedCommands" => false)
      expect(settings["crossSessionMessaging"]).to be(false)
    end

    [ "/a*b", "/a(b", "/a b", "/a\nb", "rel/path", "/a)b" ].each do |bad|
      it "refuses a hidden path #{bad.inspect}" do
        expect { described_class.settings(hidden: [ bad ], trees:) }.to raise_error(ArgumentError)
      end

      it "refuses a tree #{bad.inspect}" do
        expect { described_class.settings(hidden: [ "/h" ], trees: [ bad ]) }.to raise_error(ArgumentError)
      end
    end
  end

  describe ".parse" do
    it "reads an answer" do
      parsed = parse_fixture("answer")
      expect(parsed.conversation_id).to eq(session)
      expect(parsed.structured_output["verdict"]).to eq("needs_info")
      expect(parsed.usage).to eq(input_tokens: 24_510, cached_input_tokens: 11_856, output_tokens: 1325)
      expect(parsed.had_model_output).to be(true)
      expect(parsed.rate_limits.first["rateLimitType"]).to eq("seven_day")
      expect(parsed.commands).to eq(0)
    end

    it "reads a resumed turn" do
      parsed = parse_fixture("resumed")
      expect(parsed.conversation_id).to eq(session)
      expect(parsed.usage).to eq(input_tokens: 13_663, cached_input_tokens: 12_648, output_tokens: 463)
    end

    it "reads a missing login" do
      parsed = parse_fixture("not_logged_in")
      expect(parsed.error_code).to eq("authentication_failed")
      expect(parsed.error_texts.join).to match(/Not logged in/)
      expect(parsed.had_model_output).to be(false)
      expect(parsed.structured_output).to be_nil
    end

    it "reads an unknown model" do
      parsed = parse_fixture("bad_model")
      expect(parsed.error_code).to eq("model_not_found")
      expect(parsed.had_model_output).to be(false)
    end

    it "counts denied calls" do
      parsed = parse_fixture("denied")
      expect(parsed.denials).to eq(2)
      expect(parsed.commands).to eq(0)
      expect(parsed.had_model_output).to be(true)
    end

    it "counts commands that ran" do
      parsed = parse_fixture("bash_write")
      expect(parsed.commands).to eq(1)
      expect(parsed.denials).to eq(0)
    end

    it "sums the assistant usage once per message without a result" do
      usage = { input_tokens: 2, cache_creation_input_tokens: 100, cache_read_input_tokens: 50, output_tokens: 7 }
      parsed = parse_text(assistant([ { type: "text", text: "a" } ], usage:), assistant([ { type: "text", text: "b" } ], usage:))
      expect(parsed.usage).to eq(input_tokens: 152, cached_input_tokens: 50, output_tokens: 7)
    end

    it "counts an assistant message without an id on its own" do
      usage = { input_tokens: 1, cache_creation_input_tokens: 0, cache_read_input_tokens: 0, output_tokens: 1 }
      one = event("assistant", message: { content: [ { type: "text", text: "a" } ], usage: })
      expect(parse_text(one, one).usage).to eq(input_tokens: 2, cached_input_tokens: 0, output_tokens: 2)
    end

    it "does not count an errored assistant as model output" do
      parsed = parse_text(assistant([ { type: "text", text: "boom" } ], error: "rate_limit"))
      expect(parsed.had_model_output).to be(false)
      expect(parsed.error_code).to eq("rate_limit")
      expect(parsed.error_texts).to eq([ "boom" ])
    end

    it "adds the errors of a failed result" do
      parsed = parse_text(event("result", is_error: true, result: "bad", errors: [ "e1", 3 ], structured_output: { "a" => 1 }))
      expect(parsed.error_texts).to eq(%w[bad e1])
      expect(parsed.structured_output).to be_nil
    end

    it "reads a refusal without a fallback" do
      parsed = parse_text(event("system", subtype: "model_refusal_no_fallback", api_refusal_explanation: "cyber"))
      expect(parsed.refusal).to eq("cyber")
    end

    it "reads a refusal stop reason" do
      parsed = parse_text(assistant([ { type: "text", text: "no" } ], stop_reason: "refusal", message: { stop_reason: "refusal" }))
      expect(parsed.refusal).to be_present
    end

    it "reads safety stops" do
      expect(parse_text(event("result", safety_stops: 1)).refusal).to be_present
      expect(parse_text(event("result", safety_stops: 0)).refusal).to be_nil
    end

    it "reads a fallback model" do
      parsed = parse_text(event("system", subtype: "model_refusal_fallback", fallback_model: "claude-x"))
      expect(parsed.fallback_model).to eq("claude-x")
    end

    it "joins a failed Bash result" do
      text = "bwrap: setting up uid map: Permission denied"
      parsed = parse_text(
        assistant([ { type: "tool_use", id: "tu1", name: "Bash", input: { command: "ls" } } ]),
        event("user", message: { content: [ { type: "tool_result", tool_use_id: "tu1", is_error: true,
                                              content: [ { type: "text", text: } ] } ] })
      )
      expect(parsed.bash_calls.size).to eq(1)
      call = parsed.bash_calls.first
      expect(call.error).to be(true)
      expect(call.text).to include("bwrap")
      expect(parsed.commands).to eq(1)
    end

    it "does not count a Bash call without a result" do
      parsed = parse_text(assistant([ { type: "tool_use", id: "tu1", name: "Bash", input: {} } ]))
      expect(parsed.calls.size).to eq(1)
      expect(parsed.commands).to eq(0)
    end

    it "keeps the first 2000 characters of a result" do
      parsed = parse_text(
        assistant([ { type: "tool_use", id: "tu1", name: "Bash", input: {} } ]),
        event("user", message: { content: [ { type: "tool_result", tool_use_id: "tu1", content: "x" * 5000 } ] })
      )
      expect(parsed.calls.first.text.size).to eq(2000)
    end

    it "counts unique denied ids from both sources" do
      parsed = parse_text(
        event("system", subtype: "permission_denied", tool_use_id: "a"),
        event("result", permission_denials: [ { tool_use_id: "a" }, { tool_use_id: "b" } ])
      )
      expect(parsed.denials).to eq(2)
    end

    it "skips a line over the cap" do
      stub_const("Triage::AgyRunner::MAX_LINE_BYTES", 200)
      big = event("system", subtype: "model_refusal_fallback", fallback_model: "x" * 500)
      parsed = parse_text(big, event("system", subtype: "init", session_id: session))
      expect(parsed.fallback_model).to be_nil
      expect(parsed.conversation_id).to eq(session)
    end
  end

  describe "identity" do
    it "names the runner" do
      expect([ runner.name, runner.model, runner.effort ]).to eq(%w[claude claude-opus-5-5 high])
      expect(runner.cumulative_usage?).to be(false)
      expect(runner.refusal_ends_turn?).to be(false)
    end
  end

  describe "turns" do
    let(:box_class) do
      Class.new do
        attr_reader :calls, :seen, :schemas, :aborted

        def initialize(result, out_text, err_text)
          @result = result
          @out_text = out_text
          @err_text = err_text
          @calls = []
          @seen = []
          @schemas = []
        end

        def run(**kw)
          @calls << kw
          @seen << Dir.children(kw[:job_dir]).sort
          schema = File.join(kw[:job_dir], "result.schema.json")
          @schemas << (File.lstat(schema).file? ? File.read(schema) : File.lstat(schema).ftype)
          File.binwrite(kw[:out], @out_text.to_s)
          File.binwrite(kw[:err], @err_text.to_s)
          @result
        end

        def abort!
          @aborted = true
        end
      end
    end
    let(:out_text) { "" }
    let(:err_text) { "" }
    let(:container) { { exit_code: 0, timed_out: false, aborted: false, duration_s: 2.5 } }
    let(:box) { box_class.new(Triage::Processor::ContainerRun::Result.new(**container), out_text, err_text) }
    let(:outcome) { runner.call(paths, turn: 1, timeout: 3600) }
    let(:job_schema) { File.join(paths.job_dir, "result.schema.json") }

    before { File.write(job_schema, schema) }

    def fixture(name) = File.binread(fixtures.join("#{name}.jsonl"))

    def init = event("system", subtype: "init", session_id: session)

    def answer_event(object = { "summary" => "done" }, **extra)
      event("result", subtype: "success", is_error: false, structured_output: object, session_id: session, **extra)
    end

    def failed_result(*errors, **extra)
      event("result", subtype: "error_during_execution", is_error: true, errors:, session_id: session, **extra)
    end

    def assistant_error(code, text = "")
      assistant([ { type: "text", text: } ], error: code)
    end

    def bash(id, text, error: true)
      assistant([ { type: "tool_use", id:, name: "Bash", input: { command: "x" } } ]) +
        event("user", message: { content: [ { type: "tool_result", tool_use_id: id, is_error: error, content: text } ] })
    end

    context "with an answer" do
      let(:out_text) { fixture("answer") }

      it "returns the answer and what the box got" do
        expect(outcome).to have_attributes(
          failure_kind: nil, error_message: nil, exit_code: 0, conversation_id: session, denied: 0, commands: 0,
          structured_output: be_a(Hash), duration_s: 2.5
        )
        expect(outcome.usage[:output_tokens]).to be_positive
        kw = box.calls.last
        expect(kw).to include(mode: :agent, home_env: "CLAUDE_CONFIG_DIR", workdir: paths.job_dir, timeout: 3720,
                              home: claude_home.path, job_dir: paths.job_dir, proxy_dir: paths.proxy_dir)
        expect(kw[:cmd].last).to eq("#{Triage::Processor::Turns.where(paths.job_dir)} " \
                                    "#{Triage::Processor::Turns::INSTRUCTIONS} This turn has 60 minutes.")
      end

      it "records the limits" do
        outcome
        expect(claude_home.limits["seven_day"]["utilization"]).to eq(0.91)
      end
    end

    context "with a failed login" do
      let(:out_text) { fixture("not_logged_in") }
      let(:container) { { exit_code: 1, timed_out: false, aborted: false, duration_s: 1 } }

      it("is auth") { expect(outcome.failure_kind).to eq("auth") }

      it "keeps no conversation id of a turn without model output" do
        expect(outcome.conversation_id).to be_nil
      end
    end

    context "with an unknown model" do
      let(:out_text) { fixture("bad_model") }
      let(:container) { { exit_code: 1, timed_out: false, aborted: false, duration_s: 1 } }

      it "is an agent failure without model output" do
        expect(outcome).to have_attributes(failure_kind: "agent", had_model_output: false)
      end
    end

    {
      "rate_limit" => "usage_limit", "billing_error" => "usage_limit", "overloaded" => "capacity",
      "server_error" => "capacity", "account_on_hold" => "auth"
    }.each do |code, kind|
      context "with assistant error #{code}" do
        let(:out_text) { init + assistant_error(code) + failed_result }
        let(:container) { { exit_code: 1, timed_out: false, aborted: false, duration_s: 1 } }

        it("is #{kind}") { expect(outcome.failure_kind).to eq(kind) }
      end
    end

    context "with an unknown error and an overloaded text" do
      let(:out_text) { init + assistant_error("unknown", "Overloaded, try again later") + failed_result }
      let(:container) { { exit_code: 1, timed_out: false, aborted: false, duration_s: 1 } }

      it("is capacity") { expect(outcome.failure_kind).to eq("capacity") }
    end

    context "with a usage policy text" do
      let(:text) { "API Error: Claude Code is unable to respond to this request, which appears to violate our Usage Policy" }
      let(:out_text) { init + assistant_error("unknown", text) + failed_result }
      let(:container) { { exit_code: 1, timed_out: false, aborted: false, duration_s: 1 } }

      it("is refused") { expect(outcome.failure_kind).to eq("refused") }
    end

    context "with a refusal and no answer" do
      let(:refusal) { event("system", subtype: "model_refusal_no_fallback", api_refusal_explanation: "cyber") }
      let(:out_text) { init + refusal + event("result", subtype: "success", is_error: false, session_id: session) }

      it "is refused with the explanation" do
        expect(outcome.failure_kind).to eq("refused")
        expect(outcome.error_message).to include("cyber")
      end

      context "with an error result and exit 1" do
        let(:out_text) { init + refusal + failed_result("overloaded") }
        let(:container) { { exit_code: 1, timed_out: false, aborted: false, duration_s: 1 } }

        it("is refused") { expect(outcome.failure_kind).to eq("refused") }
      end

      context "with an answer" do
        let(:out_text) { init + refusal + answer_event }

        it("succeeds") { expect(outcome.failure_kind).to be_nil }
      end
    end

    context "with a fallback model" do
      let(:out_text) { init + event("system", subtype: "model_refusal_fallback", fallback_model: "claude-x") + answer_event }

      it "is refused naming the model" do
        expect(outcome.failure_kind).to eq("refused")
        expect(outcome.error_message).to eq("Claude Code answered with fallback model claude-x after a refusal")
      end
    end

    context "with every command failing in the sandbox" do
      let(:out_text) do
        init + (1..3).map { |i| bash("t#{i}", "bwrap: No permissions to create new namespace") }.join + failed_result
      end
      let(:container) { { exit_code: 1, timed_out: false, aborted: false, duration_s: 1 } }

      it "is sandbox" do
        expect(outcome.failure_kind).to eq("sandbox")
        expect(outcome.commands).to eq(3)
      end
    end

    context "with a mix of commands and no answer" do
      let(:out_text) do
        init + bash("t1", "ok", error: false) + bash("t2", "bwrap: x") + bash("t3", "bwrap: y") +
          event("result", subtype: "success", is_error: false, session_id: session)
      end

      it "is agent" do
        expect(outcome).to have_attributes(failure_kind: "agent", error_message: "no structured output")
      end
    end

    context "with a sandbox that is unavailable" do
      let(:out_text) { init + failed_result("sandbox required but unavailable: socat not installed") }
      let(:container) { { exit_code: 1, timed_out: false, aborted: false, duration_s: 1 } }

      it("is sandbox") { expect(outcome.failure_kind).to eq("sandbox") }
    end

    context "with denied commands" do
      let(:out_text) { fixture("denied") }

      it "does not count them as commands" do
        expect(outcome.denied).to be_positive
        expect(outcome.commands).to eq(0)
      end
    end

    context "with a timeout" do
      let(:container) { { exit_code: nil, timed_out: true, aborted: false, duration_s: 1 } }

      it "is timeout" do
        expect(outcome).to have_attributes(failure_kind: "timeout", error_message: "claude did not finish within 3720s")
      end
    end

    context "with an abort" do
      let(:container) { { exit_code: nil, timed_out: false, aborted: true, duration_s: 1 } }

      it("is aborted") { expect(outcome.failure_kind).to eq("aborted") }
    end

    context "with exit 0 and nothing else" do
      let(:out_text) { init }

      it "is agent" do
        expect(outcome).to have_attributes(failure_kind: "agent", error_message: "no structured output")
      end
    end

    context "with exit 0, no answer and a login error on stderr" do
      let(:out_text) { init }
      let(:err_text) { "Not logged in" }

      it("is auth") { expect(outcome.failure_kind).to eq("auth") }
    end

    context "with an empty refusal explanation" do
      let(:out_text) do
        init + event("system", subtype: "model_refusal_no_fallback", api_refusal_explanation: "", content: "") +
          event("result", subtype: "success", is_error: false, session_id: session)
      end

      it "uses the constant message" do
        expect(outcome).to have_attributes(failure_kind: "refused", error_message: "the model refused")
      end
    end

    context "with a long error" do
      let(:out_text) { init + failed_result("x" * 6000) }
      let(:container) { { exit_code: 1, timed_out: false, aborted: false, duration_s: 1 } }

      it "cuts the message" do
        expect(outcome.error_message.size).to eq(4000)
      end
    end

    context "with a resume reporting another session" do
      let(:other) { "11111111-2222-4333-8444-555555555555" }
      let(:out_text) { event("system", subtype: "init", session_id: other) + answer_event }

      it "is agent" do
        result = runner.resume(paths, turn: 2, timeout: 60, conversation_id: session, message: "go on")
        expect(result.failure_kind).to eq("agent")
        expect(result.conversation_id).to eq(session)
        expect(box.calls.last[:cmd]).to include("--resume", session)
      end
    end

    describe "job dir cleaning" do
      let(:out_text) { fixture("answer") }
      let(:outside) { File.join(root, "outside") }
      let(:read_by) { %w[.claude .mcp.json CLAUDE.md CLAUDE.local.md AGENTS.md AGENTS.override.md] }

      def plant
        job = paths.job_dir
        FileUtils.mkdir_p(File.join(job, ".claude"))
        (read_by - [ ".claude" ]).each { |n| File.write(File.join(job, n), "x") }
        FileUtils.mkdir_p(File.join(job, ".git"))
        FileUtils.mkdir_p(File.join(job, "sub"))
        File.write(File.join(job, "sub", "CLAUDE.md"), "keep")
        FileUtils.mkdir_p(outside)
        FileUtils.rm_f(job_schema)
        File.symlink(File.join(outside, "s"), job_schema)
      end

      it "removes what the CLI reads before a call" do
        plant
        outcome
        expect(box.seen.last).not_to include(*read_by, ".git")
        expect(box.seen.last).to include("sub")
        expect(box.schemas.last).to eq(schema)
        expect(File.exist?(File.join(paths.job_dir, "sub", "CLAUDE.md"))).to be(true)
      end

      it "removes a .git file and a .git link before a resume" do
        plant
        FileUtils.rm_rf(File.join(paths.job_dir, ".git"))
        File.write(File.join(paths.job_dir, ".git"), "gitdir: x")
        runner.resume(paths, turn: 2, timeout: 60, conversation_id: session, message: "m")
        expect(box.seen.last).not_to include(".git")
        File.symlink(outside, File.join(paths.job_dir, ".git"))
        runner.resume(paths, turn: 3, timeout: 60, conversation_id: session, message: "m")
        expect(box.seen.last).not_to include(".git")
        expect(File.directory?(outside)).to be(true)
      end
    end

    describe "argument checks" do
      it "refuses a bad conversation id and an empty message" do
        expect { runner.resume(paths, turn: 1, timeout: 60, conversation_id: "--x", message: "m") }
          .to raise_error(ArgumentError)
        expect { runner.resume(paths, turn: 1, timeout: 60, conversation_id: session, message: "") }
          .to raise_error(ArgumentError)
        expect(box.calls).to be_empty
      end

      it "refuses a NUL byte and an oversized message" do
        expect { runner.resume(paths, turn: 1, timeout: 60, conversation_id: session, message: "a\0b") }
          .to raise_error(ArgumentError)
        expect { runner.resume(paths, turn: 1, timeout: 60, conversation_id: session, message: "a" * 100_001) }
          .to raise_error(ArgumentError)
      end

      it "takes a message starting with a dash" do
        runner.resume(paths, turn: 1, timeout: 60, conversation_id: session, message: "-x")
        expect(box.calls.last[:cmd].last).to eq("-x")
      end
    end
  end
end
