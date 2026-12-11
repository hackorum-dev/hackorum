require "rails_helper"

RSpec.describe Triage::CodexRunner do
  let(:fixtures) { Rails.root.join("spec/fixtures/triage/codex") }
  let(:root) { File.realpath(Dir.mktmpdir) }
  let(:paths) { Triage::Processor::Paths.new(root:, topic_id: "t1", run_id: "r1").create! }
  let(:config) { Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, runner: "codex") }
  let(:codex_home) { Triage::Processor::CodexHome.new(root:) }
  let(:schema) { JSON.generate(type: "object", required: [ "summary" ], properties: { summary: { type: "string" } }) }
  let(:job_schema) { File.join(paths.job_dir, "result.schema.json") }
  let(:box) { TriageFakes::Box.new("", "") }
  let(:runner) { described_class.new(config:, box:, home: codex_home) }
  let(:outcome) { runner.call(paths, turn: 1, timeout: 600) }
  let(:thread_id) { "01a2337a-0efd-7600-80a3-47a2480f2c16" }

  before do
    File.write(Triage::Processor::Unpacker.schema_copy(paths), schema)
    File.write(job_schema, schema)
  end

  after { FileUtils.rm_rf(root) }

  def fixture(name) = File.binread(fixtures.join(name))

  def event(type, **fields) = "#{JSON.generate({ type:, **fields })}\n"

  def message(text) = event("item.completed", item: { id: "item_0", type: "agent_message", text: })

  def answer(object = { "summary" => "done" }) = message(JSON.generate(object))

  def command_item(status, output, exit_code: status == "completed" ? 0 : 1)
    event("item.completed", item: { id: "item_1", type: "command_execution", command: "/bin/bash -lc x",
                                    aggregated_output: output, exit_code:, status: })
  end

  def failed_turn(text) = event("error", message: text) + event("turn.failed", error: { message: text })

  def turn(out, err = "", **ran)
    box = TriageFakes::Box.new({ out:, err:, **ran })
    described_class.new(config:, box:, home: codex_home).call(paths, turn: 1, timeout: 60)
  end

  def first_prompt(minutes)
    "Your working directory is #{paths.job_dir}. Your instructions are the file README.md in it: read it first and " \
      "follow it. Your final answer is the result object the schema describes. This turn has #{minutes} minutes."
  end

  def profile
    %(permissions={triage={extends=":workspace",filesystem={"#{codex_home.path}"="none","#{paths.proxy_dir}"="none"},) +
      "#{described_class::NETWORK}}}"
  end

  def options
    [
      "--json", "--skip-git-repo-check", "--ignore-rules", "--output-schema", "#{paths.job_dir}/result.schema.json",
      "-m", config.model, "-c", %(model_reasoning_effort="#{config.effort}"),
      "-c", 'default_permissions="triage"', "-c", profile, "-c", "features.network_proxy=true",
      "-c", 'approval_policy="never"'
    ]
  end

  describe "the command" do
    it "runs codex exec in an agent container in the job dir, with the codex home and the profile" do
      outcome
      call = box.calls.first
      expect(call).to include(home: codex_home.path, home_env: "CODEX_HOME")
      expect(codex_home.path).to eq(File.realpath(File.join(root, "codex-home")))
      expect(call[:cmd]).to eq([ "codex", "exec", *options, first_prompt(10) ])
    end

    it "resumes the thread with the same options after the id and the message" do
      text = "Your working directory is #{paths.job_dir}. Go on."
      runner.resume(paths, turn: 2, timeout: 90, conversation_id: thread_id, message: text)
      expect(box.calls.first[:cmd]).to eq([ "codex", "exec", "resume", thread_id, text, *options ])
    end

    it "never passes a flag that widens the sandbox, trusts the project or writes a file" do
      box.push("")
      runner.call(paths, turn: 1, timeout: 60)
      runner.resume(paths, turn: 2, timeout: 60, conversation_id: thread_id, message: "go on")
      box.calls.each do |call|
        flags = call[:cmd].grep(/\A-/)
        expect(flags.grep(/\A--(trust|dangerously|yolo|full-auto|output-last-message|sandbox|add-dir|cd)/)).to be_empty
        expect(flags & %w[-o -s -C -p]).to be_empty
        expect(call[:cmd].each_cons(2).count { |flag, value| flag == "-c" && value.start_with?("permissions=") }).to eq(1)
      end
    end

    it "asks for the configured cyber access program on every turn, and for none without one" do
      box.push("")
      blue = described_class.new(config: config.merge(access_program: "daybreak_blue"), box:, home: codex_home)
      blue.call(paths, turn: 1, timeout: 60)
      blue.resume(paths, turn: 2, timeout: 60, conversation_id: thread_id, message: "Go on.")
      box.calls.each do |call|
        expect(call[:cmd].each_cons(2).to_a).to include([ "--cyber-access-program", "daybreak_blue" ])
      end
      outcome
      expect(box.calls.last[:cmd]).not_to include("--cyber-access-program")
    end
  end

  describe ".sandbox_options" do
    it "hides both paths from commands, keeps them off the network but on loopback, and refuses escalation" do
      expect(described_class.sandbox_options("/srv/t/codex-home", "/srv/t/ctl/1/r/proxy")).to eq(
        [ "-c", 'default_permissions="triage"',
          "-c", 'permissions={triage={extends=":workspace",filesystem={"/srv/t/codex-home"="none","/srv/t/ctl/1/r/proxy"="none"},' \
                'network={enabled=true,allow_local_binding=true,allowed_domains=[],dangerously_allow_all_unix_sockets=true}}}',
          "-c", "features.network_proxy=true",
          "-c", 'approval_policy="never"' ]
      )
    end

    it "escapes quotes and backslashes as JSON, which a TOML basic string reads alike" do
      options = described_class.sandbox_options("/a\"b\\c", "/p q\u00e9")
      expect(options[3]).to start_with(%(permissions={triage={extends=":workspace",filesystem={"/a\\"b\\\\c"="none","/p q\u00e9"="none"},network={))
    end

    it "refuses a path with a control character, DEL included" do
      [ "/p\nq", "/p\tq", "/p\0q", "/p\x1fq", "/p\x7fq" ].each do |bad|
        expect { described_class.sandbox_options(bad, "/p") }.to raise_error(ArgumentError, /control character/), bad.inspect
        expect { described_class.sandbox_options("/h", bad) }.to raise_error(ArgumentError, /control character/), bad.inspect
      end
    end

    it "takes a Pathname and does not resolve the paths itself" do
      options = described_class.sandbox_options(Pathname("/nonexistent/home"), "/nonexistent/../proxy")
      expect(options[3]).to include('{"/nonexistent/home"="none","/nonexistent/../proxy"="none"}')
    end

    it "refuses a relative path" do
      expect { described_class.sandbox_options("home", "/p") }.to raise_error(ArgumentError, /absolute/)
      expect { described_class.sandbox_options("/h", "") }.to raise_error(ArgumentError, /absolute/)
    end
  end

  describe "the job dir before a turn" do
    it "removes what codex reads and puts the schema back before codex starts, on a call and on a resume" do
      outside = File.join(root, "outside")
      FileUtils.mkdir_p(outside)
      plant = lambda do
        %w[AGENTS.md AGENTS.override.md].each { |name| File.write(File.join(paths.job_dir, name), "x") }
        FileUtils.mkdir_p(File.join(paths.job_dir, ".codex", "skills"))
        File.symlink(outside, File.join(paths.job_dir, ".agents"))
        File.write(File.join(paths.job_dir, ".git"), "gitdir: #{outside}\n")
        FileUtils.mkdir_p(File.join(paths.job_dir, "work", ".codex"))
        File.unlink(job_schema)
        File.symlink(File.join(root, "none.json"), job_schema)
      end
      plant.call
      outcome
      plant.call
      runner.resume(paths, turn: 2, timeout: 60, conversation_id: thread_id, message: "go on")
      expect(box.entries).to eq([ %w[result.schema.json work] ] * 2)
      expect(box.schemas).to eq([ schema ] * 2)
      expect(Dir.exist?(outside)).to be true
    end

    it "writes the codex config before every turn" do
      config_file = File.join(codex_home.path, "config.toml")
      wanted = File.read(Triage::Processor::CodexHome::CONFIG_PATH)
      File.write(config_file, "approval_policy = \"on-request\"\n")
      runner.call(paths, turn: 1, timeout: 60)
      expect(File.read(config_file)).to eq(wanted)
      File.write(config_file, "[projects.\"#{paths.job_dir}\"]\ntrust_level = \"trusted\"\n")
      runner.resume(paths, turn: 2, timeout: 60, conversation_id: thread_id, message: "go on")
      expect(File.read(config_file)).to eq(wanted)
    end
  end

  describe "real turns" do
    it "reads a turn with a schema answer" do
      result = turn(fixture("exec_answer.jsonl"))
      expect(result).to have_attributes(
        failure_kind: nil, error_message: nil, exit_code: 0, duration_s: 2.5, had_model_output: true, commands: 1,
        denied: 0, conversation_id: "01a2337b-8573-7982-8347-e98dd135061d",
        structured_output: { "summary" => "`echo hi` exited with code 0 and printed `hi`." },
        usage: { input_tokens: 36961, cached_input_tokens: 18304, output_tokens: 64 }
      )
    end

    it "lets a turn with a refused escalation and a failed command succeed" do
      result = turn(fixture("exec_refused_escalation.jsonl"))
      expect(result).to have_attributes(failure_kind: nil, commands: 2, conversation_id: thread_id)
      expect(result.structured_output["summary"]).to start_with("1. `wc` exited 1 with permission denied.")
      expect(result.usage).to eq(input_tokens: 94075, cached_input_tokens: 74240, output_tokens: 421)
    end

    it "reads a resumed turn" do
      box = TriageFakes::Box.new(fixture("exec_resumed.jsonl"))
      result = described_class.new(config:, box:, home: codex_home)
        .resume(paths, turn: 2, timeout: 60, conversation_id: thread_id, message: "go on")
      expect(result).to have_attributes(failure_kind: nil, conversation_id: thread_id, commands: 1)
      expect(result.structured_output["summary"]).to start_with("Before your follow-up")
      expect(result.usage).to eq(input_tokens: 132652, cached_input_tokens: 112384, output_tokens: 543)
    end
  end

  describe "failures" do
    let(:no_login) do
      "unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, " \
        "url: https://api.openai.com/v1/responses"
    end

    it "calls a missing login auth" do
      result = turn(event("thread.started", thread_id:) + failed_turn(no_login), "ERROR: #{no_login}\n", exit_code: 1)
      expect(result.failure_kind).to eq("auth")
      expect(result.error_message).to eq(no_login)
      expect(result.had_model_output).to be false
    end

    it "calls codex's cybersecurity flag refused, whatever else the text says" do
      text = "This content was flagged for possible cybersecurity risk. If this seems wrong, try rephrasing your request. " \
             "Otherwise, confirm that the access_programs.cyber parameter is set to the appropriate tier, and note that " \
             "some cybersecurity requests are still limited, even when Daybreak is on."
      expect(turn(failed_turn(text), exit_code: 1).failure_kind).to eq("refused")
      expect(turn(failed_turn("#{text} try again later, quota, unauthorized"), exit_code: 1).failure_kind).to eq("refused")
    end

    it "prefers the turn.failed message and matches both texts" do
      out = event("error", message: "Reconnecting... 1/5 (503 Service Unavailable)") +
            event("turn.failed", error: { message: "gave up" })
      result = turn(out, exit_code: 1)
      expect(result.error_message).to eq("gave up")
      expect(result.failure_kind).to eq("capacity")
    end

    it "checks only the auth pattern on stderr when no event has an error" do
      expect(turn("", "ERROR: #{no_login}\n", exit_code: 1).failure_kind).to eq("auth")
      result = turn("", "Reading additional input from stdin...\ndisk quota exceeded for /tmp\n", exit_code: 1)
      expect(result.failure_kind).to eq("agent")
      expect(result.error_message).to include("disk quota exceeded")
    end

    it "calls a turn without output an agent failure with zero usage" do
      result = turn("", exit_code: 1)
      expect(result).to have_attributes(failure_kind: "agent", had_model_output: false, usage: described_class::ZERO_USAGE,
                                        error_message: "codex failed (exit 1)", conversation_id: nil)
    end
  end

  describe "answers" do
    it "calls an exit 0 turn whose last message is not JSON an agent failure" do
      result = turn(answer + message("Done, see above."))
      expect(result).to have_attributes(failure_kind: "agent", error_message: "no structured output",
                                        had_model_output: true, structured_output: nil)
    end

    it "does not take JSON that is not an object" do
      expect(turn(message("[1,2]")).failure_kind).to eq("agent")
      expect(turn(message("42")).failure_kind).to eq("agent")
    end

    it "calls an exit 0 turn without any message an agent failure without model output" do
      result = turn(event("thread.started", thread_id:) + event("turn.completed", usage: { input_tokens: 3 }))
      expect(result).to have_attributes(failure_kind: "agent", had_model_output: false, conversation_id: thread_id)
    end

    it "keeps a success with an answer against an error event" do
      result = turn(event("error", message: "Reconnecting... 1/5 usage limit") + answer)
      expect(result.failure_kind).to be_nil
    end

    it "judges an exit 0 turn without an answer by its error text, like a failed turn" do
      {
        "You've hit your usage limit. Try again in 3 days." => "usage_limit",
        "unexpected status 401 Unauthorized" => "auth",
        "exceeded retry limit, last status: 503 Service Unavailable" => "capacity",
        "bwrap: Can't mount proc on /newroot/proc" => "sandbox",
        "model blew up" => "agent"
      }.each do |text, kind|
        result = turn(event("thread.started", thread_id:) + failed_turn(text))
        expect(result).to have_attributes(failure_kind: kind, error_message: text), text
      end
      result = turn(message("Done, see above.") + event("error", message: "stream disconnected, usage limit"))
      expect(result).to have_attributes(failure_kind: "usage_limit", error_message: "stream disconnected, usage limit")
    end

    it "keeps text the model wrote with the answer, in UTF-8" do
      expect(turn(message("I\u2019ll run it.") + answer).structured_output).to eq("summary" => "done")
    end
  end

  describe "the sandbox" do
    let(:bwrap) { "bwrap: No permissions to create a new namespace, likely because the kernel does not allow it" }

    it "calls a turn where every command failed in the sandbox a sandbox failure, even with an answer" do
      result = turn(command_item("failed", bwrap) + command_item("failed", "bwrap: setting up uid map: Permission denied") +
                    answer)
      expect(result.failure_kind).to eq("sandbox")
      expect(result.error_message).to eq("all 2 commands of the agent failed in the sandbox: #{bwrap}")
      expect(result.commands).to eq(0)
    end

    it "lets a turn succeed when a command completed" do
      result = turn(command_item("failed", bwrap) + command_item("completed", "ok\n") + answer)
      expect(result.failure_kind).to be_nil
      expect(result.commands).to eq(1)
    end

    it "counts a command that failed on its own exit status as run" do
      result = turn(command_item("failed", bwrap) + command_item("failed", "000", exit_code: 6) + answer)
      expect(result.failure_kind).to be_nil
      expect(result.commands).to eq(1)
    end

    it "does not call a turn without commands a sandbox failure" do
      expect(turn(answer)).to have_attributes(failure_kind: nil, commands: 0)
    end

    it "ignores commands still in progress or declined" do
      out = command_item("in_progress", "") + command_item("declined", "") + command_item("failed", bwrap) + answer
      expect(turn(out).failure_kind).to eq("sandbox")
    end
  end

  describe ".parse" do
    def parse(text)
      path = File.join(root, "events.jsonl")
      File.binwrite(path, text)
      described_class.parse(path, config.pattern(:sandbox))
    end

    it "sums the usage of every completed turn and counts odd values as zero" do
      out = event("turn.completed", usage: { input_tokens: 10, cached_input_tokens: 4, output_tokens: 5,
                                             reasoning_output_tokens: 3 }) +
            event("turn.completed", usage: { input_tokens: 20, cached_input_tokens: "8", output_tokens: -7 }) +
            event("turn.completed", usage: "nope")
      expect(parse(out).usage).to eq(input_tokens: 30, cached_input_tokens: 4, output_tokens: 5)
    end

    it "keeps the first thread id that is a UUID" do
      out = event("thread.started", thread_id: "--dangerously-bypass-approvals-and-sandbox") +
            event("thread.started", thread_id: thread_id) +
            event("thread.started", thread_id: "01a2337b-8573-7982-8347-e98dd135061d")
      expect(parse(out).conversation_id).to eq(thread_id)
    end
  end

  it "rejects a message codex would take for an option before codex starts" do
    expect { runner.resume(paths, turn: 1, timeout: 60, conversation_id: thread_id, message: "--full-auto") }
      .to raise_error(ArgumentError, /dash/)
    expect(box.calls).to be_empty
  end
end
