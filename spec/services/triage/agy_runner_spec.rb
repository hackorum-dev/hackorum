require "rails_helper"

RSpec.describe Triage::AgyRunner do
  let(:fixtures) { Rails.root.join("spec/fixtures/triage/agy") }
  let(:root) { Dir.mktmpdir }
  let(:paths) { Triage::Processor::Paths.new(root:, topic_id: "t1", run_id: "r1").create! }
  let(:config) { Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, runner: "agy") }
  let(:home) { instance_double(Triage::Processor::AgyHome, ensure_login!: true) }
  let(:box_class) do
    Class.new do
      attr_reader :calls, :aborted, :root, :schemas

      def initialize(result, out_text, err_text, root = "/srv/triage")
        @result = result
        @out_text = out_text
        @err_text = err_text
        @root = root
        @calls = []
        @schemas = []
      end

      def run(**kw)
        @calls << kw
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
  let(:box) { box_class.new(Triage::Processor::ContainerRun::Result.new(**container), out_text, err_text, root) }
  let(:runner) { described_class.new(config:, agy_box: box, agy_home: home) }
  let(:outcome) { runner.call(paths, turn: 1, timeout: 600) }
  let(:schema) { JSON.generate(type: "object", properties: { content: { type: "string" } }) }
  let(:job_schema) { File.join(paths.job_dir, "result.schema.json") }

  before { File.write(Triage::Processor::Unpacker.schema_copy(paths), schema) }

  after { FileUtils.rm_rf(root) }

  def fixture(name) = File.binread(fixtures.join(name))

  def result_event(result) = "#{JSON.generate({ event: "result", result: })}\n"

  def first_prompt(minutes)
    "Your working directory is #{paths.job_dir}. Your instructions are the file README.md in it: read it first and " \
      "follow it. Commands do not start in it: begin every command with `cd \"$PGT_JOB\"` (that directory) or give it " \
      "as the command's working directory, and give file tools absolute paths under it. Your final answer is the result " \
      "object the schema describes. This turn has #{minutes} minutes."
  end

  def write_fixture(name)
    File.join(root, name).tap { |path| File.binwrite(path, fixture(name)) }
  end

  def step(tokens, type: "agent_response")
    JSON.generate({ event: "step_update", step_update: { step_type: type, usage: tokens } }) + "\n"
  end

  context "with a structured answer" do
    let(:out_text) { fixture("stream_structured.jsonl") }

    it "has no failure and reads the result" do
      expect(outcome.failure_kind).to be_nil
      expect(outcome.error_message).to be_nil
      expect(outcome.structured_output).to eq("content" => "hello probe", "number" => 42)
      expect(outcome.conversation_id).to eq("8f9764d0-8b1c-48ae-a063-b50ad6f8e448")
      expect(outcome.usage).to eq(input_tokens: 15303, cached_input_tokens: 14544, output_tokens: 190)
      expect(outcome.had_model_output).to be true
      expect(outcome.duration_s).to eq(2.5)
      expect(outcome.exit_code).to eq(0)
    end
  end

  it "calls a success without structured output an agent failure" do
    box = box_class.new(Triage::Processor::ContainerRun::Result.new(**container), fixture("stream_success_tool.jsonl"), "")
    result = described_class.new(config:, agy_box: box, agy_home: home).call(paths, turn: 1, timeout: 60)
    expect(result.failure_kind).to eq("agent")
    expect(result.error_message).to eq("no structured output")
  end

  context "with a print timeout" do
    let(:container) { { exit_code: 3, timed_out: false, aborted: false, duration_s: 9.0 } }
    let(:out_text) { fixture("stream_print_timeout.jsonl") }
    let(:err_text) { fixture("stream_print_timeout.stderr.txt") }

    it "is a timeout" do
      expect(outcome.failure_kind).to eq("timeout")
      expect(outcome.error_message).to start_with("print timeout after 8s")
    end
  end

  context "with a bad model" do
    let(:container) { { exit_code: 1, timed_out: false, aborted: false, duration_s: 1.0 } }
    let(:out_text) { fixture("stream_bad_model.jsonl") }

    it "is an agent failure" do
      expect(outcome.failure_kind).to eq("agent")
      expect(outcome.error_message).to start_with("invalid model selection")
      expect(outcome.conversation_id).to be_nil
    end
  end

  context "without a login" do
    let(:container) { { exit_code: 1, timed_out: false, aborted: false, duration_s: 61.0 } }
    let(:out_text) { fixture("stream_no_login.jsonl") }

    it "is an auth failure" do
      expect(outcome.failure_kind).to eq("auth")
    end
  end

  context "with a token that is no longer valid" do
    let(:container) { { exit_code: 1, timed_out: false, aborted: false, duration_s: 1.2 } }
    let(:out_text) { fixture("stream_bad_access_token.jsonl") }
    let(:err_text) { fixture("stream_bad_access_token.stderr.txt") }

    it "is an auth failure" do
      expect(outcome.failure_kind).to eq("auth")
      expect(outcome.error_message).to start_with("Eligibility check failed:")
      expect(outcome.error_message).to include("invalid_grant")
    end
  end

  describe "agy's sandbox" do
    let(:container) { { exit_code: 0, timed_out: false, aborted: false, duration_s: 3.0 } }

    def tool_step(state, tool = "run_command", output: "Created At: x\nCommand exited with code 0.\n")
      info = state == "DONE" && output ? { "output" => output } : {}
      JSON.generate({ event: "step_update", step_update: { step_type: "tool", state:, tool_name: tool, tool_info: info } }) + "\n"
    end

    def denied(n) = [ { "action" => "command", "command" => "curl x" } ] * n

    def turn(out, err = "", **ran)
      box = box_class.new(Triage::Processor::ContainerRun::Result.new(**container.merge(ran)), out, err, root)
      described_class.new(config:, agy_box: box, agy_home: home).call(paths, turn: 1, timeout: 60)
    end

    it "lets a successful turn with a command that ran and two denied actions succeed, and counts them" do
      result = turn(tool_step("DONE") + result_event(status: "SUCCESS", structured_output: { "a" => 1 }, denied_actions: denied(2)))
      expect(result.failure_kind).to be_nil
      expect(result.denied).to eq(2)
    end

    it "calls an answer with denied actions and no command that ran a sandbox failure: the agent could run nothing" do
      out = tool_step("ERROR") + tool_step("DONE", "read_file") +
            result_event(status: "SUCCESS", structured_output: { "a" => 1 }, denied_actions: denied(1))
      result = turn(out)
      expect(result.failure_kind).to eq("sandbox")
      expect(result.error_message).to eq("agy denied 1 actions and ran no command of the agent")
    end

    it "calls no answer with every action denied a sandbox failure" do
      result = turn(tool_step("ACTIVE") + result_event(status: "SUCCESS", denied_actions: denied(3)))
      expect(result.failure_kind).to eq("sandbox")
      expect(result.denied).to eq(3)
    end

    it "calls no answer with denied actions and a command that ran a refusal that ended the turn" do
      result = turn(tool_step("DONE") + result_event(status: "SUCCESS", denied_actions: denied(1)))
      expect(result.failure_kind).to eq("denied")
      expect(result.error_message).to eq("agy refused 1 actions")
      expect(result.denied).to eq(1)
    end

    it "never reads the fallback wording on stderr" do
      err = "warning: Auto mode can't run because the terminal sandbox is unavailable\n"
      expect(turn(fixture("stream_structured.jsonl"), err).failure_kind).to be_nil
      expect(turn(result_event(status: "ERROR", error: "agent execution failed"), err, exit_code: 3).failure_kind).to eq("agent")
    end

    it "takes the wording from the error and the short_error of a failed turn" do
      expect(turn(result_event(status: "ERROR", error: "the sandbox is unavailable here"), "", exit_code: 3).failure_kind)
        .to eq("sandbox")
      err = "AGY_ERROR: #{JSON.generate(short_error: 'Auto mode is not available')}\n"
      expect(turn(result_event(status: "ERROR"), err, exit_code: 3).failure_kind).to eq("sandbox")
    end

    it "counts nothing without denied_actions" do
      expect(turn(fixture("stream_structured.jsonl")).denied).to eq(0)
    end

    it "counts a command step that ended DONE without output as not run" do
      result = turn(tool_step("DONE", output: nil) + tool_step("DONE", output: "") +
                    result_event(status: "SUCCESS", structured_output: { "a" => 1 }, denied_actions: denied(1)))
      expect(result.failure_kind).to eq("sandbox")
    end

    it "reads a real turn with refused bypasses: one denied action, four commands that ran" do
      parsed = described_class.parse(write_fixture("stream_bypass_refused.jsonl"), File.join(root, "none"))
      expect(parsed.denied).to eq(1)
      expect(parsed.commands).to eq(4)
      result = turn(fixture("stream_bypass_refused.jsonl"))
      expect(result.failure_kind).to eq("denied")
      expect(result.error_message).to start_with("permission check failed for unsandboxed \"curl")
      expect(result.commands).to eq(4)
    end

    it "reads a real turn that agy ended at a refused bypass, without an answer" do
      result = turn(fixture("stream_denied_ends_turn.jsonl"))
      expect(result).to have_attributes(failure_kind: "denied", denied: 1, commands: 2, structured_output: nil)
      expect(result.error_message).to start_with("permission check failed for unsandboxed \"curl")
      expect(result.error_message.length).to be <= described_class::REFUSAL_CHARS
    end
  end

  context "with a resource exhausted AGY_ERROR" do
    let(:container) { { exit_code: 3, timed_out: false, aborted: false, duration_s: 1.0 } }
    let(:out_text) { result_event(status: "ERROR", error: "something odd", usage: {}) }
    let(:err_text) { "noise\nAGY_ERROR: #{JSON.generate(short_error: "odd", status: "RESOURCE_EXHAUSTED", retryable: false)}\n" }

    it "is a usage limit without a matching pattern" do
      expect(outcome.failure_kind).to eq("usage_limit")
      expect(outcome.error_message).to eq("something odd")
    end
  end

  context "with a quota message" do
    let(:container) { { exit_code: 3, timed_out: false, aborted: false, duration_s: 1.0 } }
    let(:out_text) { result_event(status: "ERROR", error: "You have exhausted your quota on this model.") }

    it "is a usage limit" do
      expect(outcome.failure_kind).to eq("usage_limit")
    end
  end

  context "with a capacity message" do
    let(:container) { { exit_code: 3, timed_out: false, aborted: false, duration_s: 1.0 } }
    let(:out_text) { result_event(status: "ERROR", error: "MODEL_CAPACITY_EXHAUSTED") }

    it "is capacity" do
      expect(outcome.failure_kind).to eq("capacity")
    end
  end

  context "with a refusal the agy section names" do
    let(:config) do
      data = YAML.load_file(Triage::Processor::Config::DEFAULT_PATH)
      data["agy"]["patterns"]["refused"] = [ "declined to help" ]
      path = File.join(Dir.mktmpdir, "processor.yml")
      File.write(path, data.to_yaml)
      Triage::Processor::Config.load(path, runner: "agy")
    end
    let(:container) { { exit_code: 3, timed_out: false, aborted: false, duration_s: 1.0 } }
    let(:out_text) { result_event(status: "ERROR", error: "The model declined to help, try again later: MODEL_CAPACITY_EXHAUSTED") }

    it "is refused, before the other kinds" do
      expect(outcome.failure_kind).to eq("refused")
    end
  end

  context "with empty output" do
    let(:container) { { exit_code: 1, timed_out: false, aborted: false, duration_s: 1.0 } }

    it "is an agent failure with zero usage" do
      expect(outcome.failure_kind).to eq("agent")
      expect(outcome.had_model_output).to be false
      expect(outcome.usage).to eq(described_class::ZERO_USAGE)
      expect(outcome.error_message).to be_present
    end
  end

  context "when the container timed out" do
    let(:container) { { exit_code: 137, timed_out: true, aborted: false, duration_s: 720.0 } }

    it "is a timeout" do
      expect(outcome.failure_kind).to eq("timeout")
      expect(outcome.timed_out).to be true
    end
  end

  context "when aborted" do
    let(:container) { { exit_code: nil, timed_out: false, aborted: true, duration_s: 0.0 } }
    let(:out_text) { fixture("stream_structured.jsonl") }

    it "is aborted before anything else" do
      expect(outcome.failure_kind).to eq("aborted")
      expect(outcome.aborted).to be true
    end
  end

  context "with NUL and invalid UTF-8 in stderr" do
    let(:container) { { exit_code: 3, timed_out: false, aborted: false, duration_s: 1.0 } }
    let(:err_text) { "boom \xFF\xFE\0 more\n".b }

    it "gives a clean message" do
      message = outcome.error_message
      expect(message).to be_valid_encoding
      expect(message).not_to include("\0")
      expect(message).to include("boom")
    end
  end

  context "without a result event" do
    let(:container) { { exit_code: 3, timed_out: false, aborted: false, duration_s: 1.0 } }
    let(:out_text) do
      step({ input_tokens: 10, output_tokens: 5, thinking_tokens: 1, cache_read_tokens: 4 }) +
        step({ input_tokens: 20, output_tokens: 7, thinking_tokens: 0, cache_read_tokens: 8 })
    end

    it "sums the step usages" do
      expect(outcome.usage).to eq(input_tokens: 30, cached_input_tokens: 12, output_tokens: 13)
      expect(outcome.had_model_output).to be true
    end
  end

  context "with a binary line and a long line in the middle" do
    let(:out_text) do
      "\xFF\xFE not json\n".b + "[1,2]\n" + ("x" * (described_class::MAX_LINE_BYTES + 10)) + "\n" +
        fixture("stream_structured.jsonl")
    end

    it "ignores them" do
      expect(outcome.failure_kind).to be_nil
      expect(outcome.structured_output).to eq("content" => "hello probe", "number" => 42)
    end
  end

  context "with two result events" do
    let(:out_text) do
      result_event(status: "ERROR", error: "first") +
        result_event(status: "SUCCESS", structured_output: { "a" => 1 }, usage: { input_tokens: 3 })
    end

    it "uses the last" do
      expect(outcome.failure_kind).to be_nil
      expect(outcome.structured_output).to eq("a" => 1)
      expect(outcome.usage[:input_tokens]).to eq(3)
    end
  end

  context "with a structured output that is not a hash" do
    let(:out_text) { result_event(status: "SUCCESS", structured_output: [ 1 ]) }

    it "does not count" do
      expect(outcome.structured_output).to be_nil
      expect(outcome.failure_kind).to eq("agent")
    end
  end

  context "with odd usage values" do
    let(:container) { { exit_code: 3, timed_out: false, aborted: false, duration_s: 1.0 } }
    let(:out_text) do
      result_event(status: "ERROR", error: "x",
                   usage: { input_tokens: -5, output_tokens: "12", thinking_tokens: 3, cache_read_tokens: 7 })
    end

    it "counts them as zero" do
      expect(outcome.usage).to eq(input_tokens: 0, cached_input_tokens: 7, output_tokens: 3)
    end
  end

  context "with an AGY_ERROR line that is not JSON" do
    let(:container) { { exit_code: 3, timed_out: false, aborted: false, duration_s: 1.0 } }
    let(:err_text) { "AGY_ERROR: {nope\n" }

    it "ignores it" do
      expect(described_class.parse(paths.events(1), paths.stderr(1)).agy_error).to be_nil
      expect(outcome.failure_kind).to eq("agent")
      expect(outcome.error_message).to include("AGY_ERROR")
    end
  end

  context "with a very long error" do
    let(:container) { { exit_code: 3, timed_out: false, aborted: false, duration_s: 1.0 } }
    let(:out_text) { result_event(status: "ERROR", error: "e" * 9000) }

    it "cuts the message" do
      expect(outcome.error_message.length).to eq(4000)
    end
  end

  describe "classification order" do
    let(:ok_events) { fixture("stream_structured.jsonl") }
    let(:fail_container) { { exit_code: 3, timed_out: false, aborted: false, duration_s: 1.0 } }
    let(:container) { fail_container }

    def kind(out, err = "", **ran)
      box = box_class.new(Triage::Processor::ContainerRun::Result.new(**container.merge(ran)), out, err)
      described_class.new(config:, agy_box: box, agy_home: home).call(paths, turn: 1, timeout: 60)
    end

    def agy_error(**fields) = "AGY_ERROR: #{JSON.generate(fields)}\n"

    it "puts aborted before success" do
      expect(kind(ok_events, "", exit_code: 0, aborted: true).failure_kind).to eq("aborted")
    end

    it "puts a container timeout before success" do
      expect(kind(ok_events, "", exit_code: 0, timed_out: true).failure_kind).to eq("timeout")
    end

    it "puts print_timeout before the limit text" do
      out = result_event(status: "ERROR", error: "You have exhausted your quota on this model.", finished_reason: "print_timeout")
      expect(kind(out).failure_kind).to eq("timeout")
    end

    it "sees a timeout only in the AGY_ERROR line" do
      out = result_event(status: "ERROR", error: "slow")
      expect(kind(out, agy_error(reason: "print_timeout", short_error: "slow")).failure_kind).to eq("timeout")
    end

    it "fails exit 0 with status ERROR" do
      expect(kind(result_event(status: "ERROR", error: "boom"), "", exit_code: 0).failure_kind).to eq("agent")
    end

    it "never counts a non-zero exit as success" do
      out = result_event(status: "SUCCESS", structured_output: { "a" => 1 })
      result = kind(out, agy_error(short_error: "model blew up", status: "INTERNAL"))
      expect(result.failure_kind).to eq("agent")
      expect(result.error_message).to eq("model blew up")
    end

    it "does not read the response text of a success" do
      out = result_event(status: "SUCCESS", response: "quota authentication failed", structured_output: { "a" => 1 })
      expect(kind(out, "", exit_code: 0).failure_kind).to be_nil
    end

    it "takes the message from short_error when the result has no error" do
      result = kind(result_event(status: "ERROR"), agy_error(short_error: "from short"))
      expect(result.error_message).to eq("from short")
    end

    it "prefers RESOURCE_EXHAUSTED over an auth text" do
      out = result_event(status: "ERROR", error: "authentication failed")
      expect(kind(out, agy_error(status: "RESOURCE_EXHAUSTED")).failure_kind).to eq("usage_limit")
    end

    it "prefers UNAUTHENTICATED over a quota text" do
      out = result_event(status: "ERROR", error: "quota")
      expect(kind(out, agy_error(status: "UNAUTHENTICATED")).failure_kind).to eq("auth")
    end

    it "finds a quota wording only in short_error" do
      out = result_event(status: "ERROR", error: "agent execution failed")
      err = agy_error(short_error: "You have exhausted your quota on this model.")
      expect(kind(out, err).failure_kind).to eq("usage_limit")
    end

    it "matches auth text without a status" do
      expect(kind(result_event(status: "ERROR", error: "authentication failed or timed out")).failure_kind).to eq("auth")
    end

    it "checks auth before the limit text" do
      out = result_event(status: "ERROR", error: "authentication failed or timed out, quota")
      expect(kind(out).failure_kind).to eq("auth")
    end

    it "does not take a password failure of a test server for a lost login" do
      out = result_event(status: "ERROR")
      expect(kind(out, "FATAL:  password authentication failed for user \"x\"\n").failure_kind).to eq("agent")
      expect(kind(result_event(status: "ERROR", error: "password authentication failed for user \"x\"")).failure_kind)
        .to eq("agent")
    end

    it "checks the limit text before capacity" do
      out = result_event(status: "ERROR", error: "quota, capacity")
      expect(kind(out).failure_kind).to eq("usage_limit")
    end

    it "does not take a sign in hint for auth" do
      out = result_event(status: "ERROR", error: "You have exhausted your quota. Sign in to upgrade.")
      expect(kind(out).failure_kind).to eq("usage_limit")
    end

    it "keeps a success with structured output against an exhausted AGY_ERROR" do
      out = result_event(status: "SUCCESS", structured_output: { "a" => 1 })
      err = agy_error(short_error: "You have exhausted your quota on this model.", status: "RESOURCE_EXHAUSTED", retryable: false)
      result = kind(out, err, exit_code: 0)
      expect(result.failure_kind).to be_nil
      expect(result.error_message).to be_nil
    end

    %w[RESOURCE_EXHAUSTED UNAUTHENTICATED].each do |status|
      it "puts a print timeout before the #{status} status" do
        out = result_event(status: "ERROR", error: "slow", finished_reason: "print_timeout")
        expect(kind(out, agy_error(status:)).failure_kind).to eq("timeout")
      end
    end

    it "fails a killed client even with a successful result" do
      out = result_event(status: "SUCCESS", structured_output: { "a" => 1 })
      result = kind(out, "", exit_code: nil)
      expect(result.failure_kind).to eq("agent")
      expect(result.error_message).to eq("agy failed (no exit status)")
    end

    it "does not classify a success without structured output" do
      err = agy_error(short_error: "You have exhausted your quota on this model.", status: "RESOURCE_EXHAUSTED")
      result = kind(result_event(status: "SUCCESS"), err, exit_code: 0)
      expect(result.failure_kind).to eq("agent")
      expect(result.error_message).to eq("no structured output")
    end

    it "checks only the auth pattern on the stderr tail" do
      out = result_event(status: "ERROR")
      expect(kind(out, "disk quota exceeded for /tmp\n").failure_kind).to eq("agent")
      expect(kind(out, "capacity overloaded\n").failure_kind).to eq("agent")
      expect(kind(out, "URL to log in: https://example.test\n").failure_kind).to eq("auth")
    end

    it "words a killed process" do
      expect(kind("", "", exit_code: nil).error_message).to eq("agy failed (no exit status)")
    end
  end

  describe "text guards" do
    it "rejects a long or NUL prompt text" do
      expect { runner.resume(paths, turn: 1, timeout: 60, conversation_id: "8f9764d0-8b1c", message: "a" * 100_001) }
        .to raise_error(ArgumentError, /longer than/)
      expect { runner.resume(paths, turn: 1, timeout: 60, conversation_id: "8f9764d0-8b1c", message: "a\0b") }
        .to raise_error(ArgumentError, /NUL/)
      expect(box.calls).to be_empty
    end

    it "accepts a message at the limit" do
      runner.resume(paths, turn: 1, timeout: 60, conversation_id: "8f9764d0-8b1c", message: "a" * 100_000)
      expect(box.calls.size).to eq(1)
    end
  end

  describe "the box call" do
    it "runs the agy command in an agent container" do
      outcome
      call = box.calls.first
      expect(call).to include(
        mode: :agent, name: "triage-r1-1", timeout: 720, out: paths.events(1), err: paths.stderr(1),
        home: paths.home, proxy_dir: paths.proxy_dir, job_dir: paths.job_dir, env_file: paths.env_file
      )
      settings = JSON.generate("agentMode" => "accept-edits", "toolPermission" => "proceed-in-sandbox",
                               "enableTerminalSandbox" => true, "allowNonWorkspaceAccess" => false)
      expect(call[:cmd]).to eq(
        [ "agy", "-p", first_prompt(10), "--model", config.model, "--output-format", "stream-json",
          "--json-schema", File.join(paths.job_dir, "result.schema.json"), "--mode", "accept-edits", "--settings", settings,
          "--print-timeout", "600s",
          "--add-dir", "#{root}/src", "--add-dir", "#{root}/inst", "--add-dir", "#{root}/build", "--add-dir", "#{root}/repo.git",
          "--add-dir", "/opt/triage" ]
      )
      expect(JSON.parse(settings)).to eq(JSON.parse(File.read(Triage::Processor::AgyHome::SETTINGS_PATH)))
      expect(call[:cmd]).not_to include("--dangerously-skip-permissions")
      expect(outcome.command).to eq(call[:cmd])
    end

    it "adds no directory that holds the job's agy home or the control dir" do
      outcome
      cmd = box.calls.first[:cmd]
      added = cmd.each_cons(2).select { |flag, _| flag == "--add-dir" }.map(&:last)
      expect(added.size).to eq(5)
      [ paths.home, paths.ctl_dir, File.join(root, "agy-home"), paths.job_dir ].each do |hidden|
        expect(added).to all(satisfy { |dir| hidden != dir && !hidden.start_with?("#{dir}/") })
      end
    end

    context "with skip_permissions" do
      let(:config) do
        Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, runner: "agy").merge(skip_permissions: true)
      end

      it "bypasses agy's permissions instead of its sandbox, without mode and settings" do
        expect(outcome.command).to eq(
          [ "agy", "-p", first_prompt(10), "--model", config.model, "--output-format", "stream-json",
            "--json-schema", File.join(paths.job_dir, "result.schema.json"), "--dangerously-skip-permissions",
            "--print-timeout", "600s",
            "--add-dir", "#{root}/src", "--add-dir", "#{root}/inst", "--add-dir", "#{root}/build", "--add-dir", "#{root}/repo.git",
            "--add-dir", "/opt/triage" ]
        )
      end
    end

    it "tells the first turn how many whole minutes it has, at least one" do
      { 3600 => 60, 1500 => 25, 300 => 5, 59 => 1 }.each_with_index do |(seconds, minutes), i|
        runner.call(paths, turn: i + 1, timeout: seconds)
        expect(box.calls.last[:cmd][2]).to eq(first_prompt(minutes))
        expect(box.calls.last[:cmd]).to include("--print-timeout", "#{seconds}s")
      end
    end

    it "builds the same command for another job dir, as the sandbox test does" do
      cmd = runner.command("/tmp/x/job", "hi", 120)
      expect(cmd.first(3)).to eq(%w[agy -p hi])
      expect(cmd).to include("--json-schema", "/tmp/x/job/result.schema.json", "--mode", "accept-edits", "--print-timeout", "120s")
      expect(cmd.last(2)).to eq([ "--add-dir", "/opt/triage" ])
    end

    it "adds the conversation and the message on resume" do
      runner.resume(paths, turn: 2, timeout: 90, conversation_id: "8f9764d0-8b1c", message: "fix it")
      call = box.calls.first
      expect(call[:name]).to eq("triage-r1-2")
      expect(call[:timeout]).to eq(210)
      expect(call[:cmd][0..2]).to eq([ "agy", "-p", "fix it" ])
      expect(call[:cmd]).to include("--print-timeout", "90s")
      expect(call[:cmd].last(2)).to eq([ "--conversation", "8f9764d0-8b1c" ])
      expect(call[:cmd].join(" ")).not_to include(described_class::INSTRUCTIONS)
    end

    it "puts the control copy of the schema over a link to a file outside the job dir before agy starts" do
      target = File.join(root, "secret.json")
      File.write(target, '{"token":"secret"}')
      File.symlink(target, job_schema)
      outcome
      expect(box.schemas).to eq([ schema ])
      expect(File.lstat(job_schema)).to be_file
      expect(File.read(target)).to eq('{"token":"secret"}')
    end

    it "puts the schema back on resume, over a dangling link or a directory" do
      File.symlink(File.join(root, "none.json"), job_schema)
      runner.resume(paths, turn: 2, timeout: 90, conversation_id: "8f9764d0-8b1c", message: "go on")
      File.unlink(job_schema)
      FileUtils.mkdir_p(File.join(job_schema, "x"))
      runner.resume(paths, turn: 3, timeout: 90, conversation_id: "8f9764d0-8b1c", message: "go on")
      expect(box.schemas).to eq([ schema, schema ])
      expect(File.exist?(File.join(root, "none.json"))).to be false
    end

    it "does not start agy without the control copy of the schema" do
      File.unlink(Triage::Processor::Unpacker.schema_copy(paths))
      expect { outcome }.to raise_error(Errno::ENOENT)
      expect(box.calls).to be_empty
    end

    it "rejects bad arguments" do
      expect { runner.call(paths, turn: 0, timeout: 60) }.to raise_error(ArgumentError)
      expect { runner.call(paths, turn: 1, timeout: 0) }.to raise_error(ArgumentError)
      expect { runner.resume(paths, turn: 1, timeout: 60, conversation_id: "x; rm -rf /", message: "m") }
        .to raise_error(ArgumentError)
      expect { runner.resume(paths, turn: 1, timeout: 60, conversation_id: "8f9764d0-8b1c", message: "") }
        .to raise_error(ArgumentError)
      expect(box.calls).to be_empty
    end
  end

  describe "#prepare_home!" do
    it "raises the home's NoLogin" do
      allow(home).to receive(:ensure_login!).and_raise(Triage::Processor::AgyHome::NoLogin, "no login")
      expect { runner.prepare_home! }.to raise_error(Triage::Processor::AgyHome::NoLogin)
    end
  end

  it "delegates abort! and the model" do
    runner.abort!
    expect(box.aborted).to be true
    expect(runner.model).to eq(config.model)
    expect(runner.effort).to eq(config.effort)
  end

  it "has cumulative usage, its name and the neutral result" do
    expect(runner.cumulative_usage?).to be(true)
    expect(runner.name).to eq("agy")
    expect(runner.refusal_ends_turn?).to be(true)
    expect(described_class::Result).to be(Triage::Processor::Turns::Result)
  end

  describe ".stderr_tail" do
    it "returns the last 4000 bytes, clean" do
      path = File.join(root, "err.txt")
      File.binwrite(path, "a" * 5000 + "\xFF\0z".b)
      tail = described_class.stderr_tail(path)
      expect(tail).to be_valid_encoding
      expect(tail).not_to include("\0")
      expect(tail.bytesize).to be <= 4000 + 4
      expect(tail).to end_with("z")
    end

    it "leaves out the start of a large file" do
      path = File.join(root, "big.txt")
      File.binwrite(path, "START" + "m" * 6000 + "END")
      tail = described_class.stderr_tail(path)
      expect(tail).not_to include("START")
      expect(tail).to end_with("END")
    end

    it "is empty for a missing file" do
      expect(described_class.stderr_tail(File.join(root, "none"))).to eq("")
    end
  end
end
