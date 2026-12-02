require "rails_helper"

RSpec.describe Triage::CodexRunner do
  let(:fixtures) { Rails.root.join("spec/fixtures/triage/codex") }
  let(:root) { File.realpath(Dir.mktmpdir) }
  let(:paths) { Triage::Processor::Paths.new(root:, topic_id: "t1", run_id: "r1").create! }
  let(:config) { Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, runner: "codex") }
  let(:codex_home) { Triage::Processor::CodexHome.new(root:) }
  let(:schema) { JSON.generate(type: "object", required: [ "summary" ], properties: { summary: { type: "string" } }) }
  let(:job_schema) { File.join(paths.job_dir, "result.schema.json") }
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
  let(:runner) { described_class.new(config:, agy_box: box, codex_home:) }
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
    box = box_class.new(Triage::Processor::ContainerRun::Result.new(**container.merge(ran)), out, err)
    described_class.new(config:, agy_box: box, codex_home:).call(paths, turn: 1, timeout: 60)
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
      expect(call).to include(
        mode: :agent, name: "triage-r1-1", timeout: 720, out: paths.events(1), err: paths.stderr(1),
        home: codex_home.path, home_env: "CODEX_HOME", workdir: paths.job_dir,
        proxy_dir: paths.proxy_dir, job_dir: paths.job_dir, env_file: paths.env_file
      )
      expect(call[:cmd]).to eq([ "codex", "exec", *options, first_prompt(10) ])
      expect(outcome.command).to eq(call[:cmd])
    end

    it "resumes the thread with the same options after the id and the message" do
      text = "Your working directory is #{paths.job_dir}. Go on."
      runner.resume(paths, turn: 2, timeout: 90, conversation_id: thread_id, message: text)
      call = box.calls.first
      expect(call).to include(name: "triage-r1-2", timeout: 210, home: codex_home.path, home_env: "CODEX_HOME",
                              workdir: paths.job_dir)
      expect(call[:cmd]).to eq([ "codex", "exec", "resume", thread_id, text, *options ])
      expect(call[:cmd].join(" ")).not_to include(described_class::INSTRUCTIONS)
    end

    it "never passes a flag that widens the sandbox, trusts the project or writes a file" do
      runner.call(paths, turn: 1, timeout: 60)
      runner.resume(paths, turn: 2, timeout: 60, conversation_id: thread_id, message: "go on")
      box.calls.each do |call|
        flags = call[:cmd].grep(/\A-/)
        expect(flags.grep(/\A--(trust|dangerously|yolo|full-auto|output-last-message|sandbox|add-dir|cd)/)).to be_empty
        expect(flags & %w[-o -s -C -p]).to be_empty
        expect(call[:cmd].each_cons(2).count { |flag, value| flag == "-c" && value.start_with?("permissions=") }).to eq(1)
      end
    end

    it "names the real paths of the codex home and the proxy dir" do
      outcome
      expect(codex_home.path).to eq(File.realpath(File.join(root, "codex-home")))
      expect(File.realpath(paths.proxy_dir)).to eq(paths.proxy_dir)
      expect(box.calls.first[:cmd]).to include(profile)
    end

    it "refuses a proxy dir reached through a link, before codex starts" do
      link = File.join(Dir.mktmpdir, "link")
      File.symlink(root, link)
      linked = Triage::Processor::Paths.new(root: link, topic_id: "t1", run_id: "r1")
      expect { runner.call(linked, turn: 1, timeout: 60) }.to raise_error(ArgumentError, /not a real path/)
      expect(box.calls).to be_empty
    ensure
      FileUtils.rm_rf(File.dirname(link))
    end

    it "tells the first turn how many whole minutes it has, at least one" do
      { 3600 => 60, 1500 => 25, 59 => 1 }.each_with_index do |(seconds, minutes), i|
        runner.call(paths, turn: i + 1, timeout: seconds)
        expect(box.calls.last[:cmd].last).to eq(first_prompt(minutes))
        expect(box.calls.last[:timeout]).to eq(seconds + 120)
      end
    end

    it "asks for the configured cyber access program on every turn, and for none without one" do
      blue = described_class.new(config: config.merge(access_program: "daybreak_blue"), agy_box: box, codex_home:)
      blue.call(paths, turn: 1, timeout: 60)
      blue.resume(paths, turn: 2, timeout: 60, conversation_id: thread_id, message: "Go on.")
      box.calls.each do |call|
        expect(call[:cmd].each_cons(2).to_a).to include([ "--cyber-access-program", "daybreak_blue" ])
      end
      outcome
      expect(box.calls.last[:cmd]).not_to include("--cyber-access-program")
    end

    it "takes the model and the effort of the config" do
      runner = described_class.new(config: config.merge(model: "gpt-other", effort: "low"), agy_box: box, codex_home:)
      expect(runner.call(paths, turn: 1, timeout: 60).command).to include("-m", "gpt-other", 'model_reasoning_effort="low"')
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

  describe ".hidden_paths" do
    it "creates the proxy dir and answers both real paths" do
      proxy = File.join(root, "ctl", "x", "proxy")
      expect(described_class.hidden_paths(Pathname(codex_home.path), proxy)).to eq([ codex_home.path, proxy ])
      expect(File.directory?(proxy)).to be true
    end

    it "refuses a path through a link" do
      File.symlink(codex_home.path, File.join(root, "home-link"))
      expect { described_class.hidden_paths(File.join(root, "home-link"), File.join(root, "proxy")) }
        .to raise_error(ArgumentError, "#{root}/home-link is not a real path")
      expect { described_class.hidden_paths(codex_home.path, File.join(root, "home-link", "proxy")) }
        .to raise_error(ArgumentError, /not a real path/)
    end
  end

  describe "the job dir before a turn" do
    it "removes AGENTS.md and AGENTS.override.md before codex starts" do
      %w[AGENTS.md AGENTS.override.md README.md].each { |name| File.write(File.join(paths.job_dir, name), "x") }
      outcome
      expect(box.seen.first).to eq(%w[README.md result.schema.json])
    end

    it "removes an AGENTS.md link without touching its target" do
      target = File.join(root, "target.md")
      File.write(target, "keep")
      File.symlink(target, File.join(paths.job_dir, "AGENTS.md"))
      File.symlink(File.join(root, "none.md"), File.join(paths.job_dir, "AGENTS.override.md"))
      outcome
      expect(box.seen.first).to eq(%w[result.schema.json])
      expect(File.read(target)).to eq("keep")
    end

    it "removes an AGENTS.md directory" do
      FileUtils.mkdir_p(File.join(paths.job_dir, "AGENTS.md", "sub"))
      outcome
      expect(box.seen.first).to eq(%w[result.schema.json])
    end

    it "removes the skills dir and a git repo, keeping what their links point at" do
      outside = File.join(root, "outside")
      FileUtils.mkdir_p(File.join(outside, "skills", "x"))
      File.write(File.join(outside, "skills", "x", "SKILL.md"), "keep")
      FileUtils.mkdir_p(File.join(paths.job_dir, ".agents", "skills", "y"))
      File.write(File.join(paths.job_dir, ".agents", "skills", "y", "SKILL.md"), "---\nname: y\n---\n")
      File.symlink(File.join(outside, "skills"), File.join(paths.job_dir, ".agents", "linked"))
      FileUtils.mkdir_p(File.join(paths.job_dir, ".git", "refs"))
      File.write(File.join(paths.job_dir, ".git", "HEAD"), "ref: refs/heads/master\n")
      File.symlink(File.join(outside, "skills", "x", "SKILL.md"), File.join(paths.job_dir, ".git", "config"))
      FileUtils.mkdir_p(File.join(paths.job_dir, "work", ".git"))
      outcome
      expect(box.seen.first).to eq(%w[result.schema.json work])
      expect(File.read(File.join(outside, "skills", "x", "SKILL.md"))).to eq("keep")
      expect(Dir.exist?(File.join(paths.job_dir, "work", ".git"))).to be true
    end

    it "removes a .git file, a .git link and an .agents link without following them" do
      outside = File.join(root, "outside")
      FileUtils.mkdir_p(File.join(outside, "skills"))
      File.write(File.join(paths.job_dir, ".git"), "gitdir: #{outside}\n")
      File.symlink(outside, File.join(paths.job_dir, ".agents"))
      outcome
      expect(box.seen.first).to eq(%w[result.schema.json])
      File.symlink(outside, File.join(paths.job_dir, ".git"))
      runner.call(paths, turn: 2, timeout: 60)
      expect(box.seen.last).to eq(%w[result.schema.json])
      expect(Dir.exist?(File.join(outside, "skills"))).to be true
    end

    it "removes a .codex dir that code outside the sandbox planted, without following its links" do
      outside = File.join(root, "outside")
      FileUtils.mkdir_p(outside)
      File.write(File.join(outside, "keep.toml"), "keep")
      dir = File.join(paths.job_dir, ".codex")
      FileUtils.mkdir_p(File.join(dir, "hooks"))
      FileUtils.mkdir_p(File.join(dir, "skills", "x"))
      File.write(File.join(dir, "config.toml"), "approval_policy = \"on-request\"\n")
      File.symlink(outside, File.join(dir, "agents"))
      FileUtils.mkdir_p(File.join(paths.job_dir, "work", ".codex"))
      outcome
      expect(box.seen.first).to eq(%w[result.schema.json work])
      expect(File.read(File.join(outside, "keep.toml"))).to eq("keep")
      File.symlink(outside, dir)
      runner.call(paths, turn: 2, timeout: 60)
      expect(box.seen.last).to eq(%w[result.schema.json work])
      expect(Dir.exist?(outside)).to be true
    end

    it "does it again on resume" do
      %w[AGENTS.md .agents .codex .git].each { |name| FileUtils.mkdir_p(File.join(paths.job_dir, name)) }
      runner.resume(paths, turn: 2, timeout: 60, conversation_id: thread_id, message: "go on")
      expect(box.seen.first).to eq(%w[result.schema.json])
    end

    it "puts the control copy of the schema over a link to a file outside the job dir before codex starts" do
      secret = File.join(codex_home.path, "auth.json")
      File.write(secret, '{"tokens":{"access_token":"secret"}}')
      File.unlink(job_schema)
      File.symlink(secret, job_schema)
      outcome
      expect(box.schemas).to eq([ schema ])
      expect(File.lstat(job_schema)).to be_file
      expect(File.read(secret)).to eq('{"tokens":{"access_token":"secret"}}')
    end

    it "puts the schema back on resume too" do
      File.unlink(job_schema)
      File.symlink(File.join(root, "none.json"), job_schema)
      runner.resume(paths, turn: 2, timeout: 60, conversation_id: thread_id, message: "go on")
      expect(box.schemas).to eq([ schema ])
      expect(File.exist?(File.join(root, "none.json"))).to be false
    end

    it "puts the checked schema back over a changed file or a directory" do
      File.write(job_schema, "{}")
      runner.call(paths, turn: 1, timeout: 60)
      expect(File.read(job_schema)).to eq(schema)
      File.unlink(job_schema)
      FileUtils.mkdir_p(File.join(job_schema, "x"))
      runner.call(paths, turn: 2, timeout: 60)
      expect(File.read(job_schema)).to eq(schema)
    end

    it "does not start codex without the checked schema" do
      File.unlink(Triage::Processor::Unpacker.schema_copy(paths))
      expect { outcome }.to raise_error(Errno::ENOENT)
      expect(box.calls).to be_empty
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
      box = box_class.new(Triage::Processor::ContainerRun::Result.new(**container), fixture("exec_resumed.jsonl"), "")
      result = described_class.new(config:, agy_box: box, codex_home:)
        .resume(paths, turn: 2, timeout: 60, conversation_id: thread_id, message: "go on")
      expect(result).to have_attributes(failure_kind: nil, conversation_id: thread_id, commands: 1)
      expect(result.structured_output["summary"]).to start_with("Before your follow-up")
      expect(result.usage).to eq(input_tokens: 132652, cached_input_tokens: 112384, output_tokens: 543)
    end

    it "fails a resumed turn in which codex started another thread, keeping the one it was asked for" do
      asked = "01a2337a-0efd-7600-80a3-000000000001"
      box = box_class.new(Triage::Processor::ContainerRun::Result.new(**container), fixture("exec_resumed.jsonl"), "")
      result = described_class.new(config:, agy_box: box, codex_home:)
        .resume(paths, turn: 2, timeout: 60, conversation_id: asked, message: "go on")
      expect(result).to have_attributes(
        failure_kind: "agent", conversation_id: asked, had_model_output: true,
        error_message: "codex started a new thread #{thread_id} instead of resuming #{asked}"
      )
    end

    it "keeps the id it was asked for when a resumed turn names no thread" do
      result = runner.resume(paths, turn: 2, timeout: 60, conversation_id: thread_id, message: "go on")
      expect(result.conversation_id).to eq(thread_id)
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

    it "calls a refresh failure auth" do
      text = "Your access token could not be refreshed because your refresh token was already used."
      expect(turn(failed_turn(text), exit_code: 1).failure_kind).to eq("auth")
    end

    it "calls a usage limit usage_limit" do
      text = "You've hit your usage limit. Upgrade to Pro or try again in 3 days 2 hours."
      expect(turn(failed_turn(text), exit_code: 1).failure_kind).to eq("usage_limit")
    end

    it "calls an unavailable service capacity" do
      text = "exceeded retry limit, last status: 503 Service Unavailable"
      expect(turn(failed_turn(text), exit_code: 1).failure_kind).to eq("capacity")
    end

    it "calls a sandbox setup error sandbox" do
      expect(turn(failed_turn("bwrap: Can't mount proc on /newroot/proc"), exit_code: 1).failure_kind).to eq("sandbox")
    end

    it "calls any other error agent, with its message" do
      result = turn(failed_turn("model blew up"), exit_code: 1)
      expect(result.failure_kind).to eq("agent")
      expect(result.error_message).to eq("model blew up")
    end

    it "calls codex's cybersecurity flag refused, whatever else the text says" do
      text = "This content was flagged for possible cybersecurity risk. If this seems wrong, try rephrasing your request. " \
             "Otherwise, confirm that the access_programs.cyber parameter is set to the appropriate tier, and note that " \
             "some cybersecurity requests are still limited, even when Daybreak is on."
      expect(turn(failed_turn(text), exit_code: 1).failure_kind).to eq("refused")
      expect(turn(failed_turn("#{text} try again later, quota, unauthorized"), exit_code: 1).failure_kind).to eq("refused")
    end

    it "checks sandbox, then auth, then the limit, then capacity" do
      expect(turn(failed_turn("sandbox: 401 Unauthorized"), exit_code: 1).failure_kind).to eq("sandbox")
      expect(turn(failed_turn("Unauthorized and usage limit"), exit_code: 1).failure_kind).to eq("auth")
      expect(turn(failed_turn("usage limit, 503 Service Unavailable"), exit_code: 1).failure_kind).to eq("usage_limit")
    end

    it "does not take a status code inside an id for the kind" do
      text = "Server is busy, try again later (request id: req_4015cf2e, cf-ray: 8e401a2b3c4d5e6f-FRA)"
      expect(turn(failed_turn(text), exit_code: 1).failure_kind).to eq("capacity")
      text = "stream disconnected (request id: req_5503af, cf-ray: 8e503a2b3c4d5e6f-FRA)"
      expect(turn(failed_turn(text), exit_code: 1).failure_kind).to eq("agent")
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
      expect(turn("", exit_code: nil).error_message).to eq("codex failed (no exit status)")
    end

    it "never counts a non-zero exit as success" do
      result = turn(answer + event("turn.completed", usage: { input_tokens: 5 }), exit_code: 1)
      expect(result.failure_kind).to eq("agent")
      expect(result.structured_output).to eq("summary" => "done")
    end

    it "cuts a long message and cleans NUL and bad UTF-8" do
      expect(turn(failed_turn("e" * 9000), exit_code: 1).error_message.length).to eq(4000)
      message = turn("", "boom \xFF\xFE\0 more\n".b, exit_code: 3).error_message
      expect(message).to be_valid_encoding
      expect(message).not_to include("\0")
      expect(message).to include("boom")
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
      expect(turn(answer).failure_kind).to be_nil
      expect(turn(answer).commands).to eq(0)
    end

    it "ignores commands still in progress or declined" do
      out = command_item("in_progress", "") + command_item("declined", "") + command_item("failed", bwrap) + answer
      expect(turn(out).failure_kind).to eq("sandbox")
    end

    it "puts aborted first, then the sandbox, then a timeout" do
      out = command_item("failed", bwrap) + answer
      expect(turn(out, exit_code: nil, aborted: true).failure_kind).to eq("aborted")
      expect(turn(out, exit_code: 137, timed_out: true).failure_kind).to eq("sandbox")
    end
  end

  describe "timeout and abort" do
    it "calls a container timeout a timeout, even with an answer" do
      result = turn(fixture("exec_answer.jsonl"), exit_code: 137, timed_out: true, duration_s: 180.0)
      expect(result).to have_attributes(failure_kind: "timeout", timed_out: true,
                                        error_message: "codex did not finish within 180s")
      expect(result.usage[:input_tokens]).to eq(36961)
    end

    it "calls an aborted turn aborted before anything else" do
      result = turn(fixture("exec_answer.jsonl"), exit_code: nil, aborted: true)
      expect(result).to have_attributes(failure_kind: "aborted", aborted: true)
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

    it "skips binary, long and non-object lines" do
      out = "\xFF\xFE not json\n".b + "[1,2]\n" + ("x" * (Triage::AgyRunner::MAX_LINE_BYTES + 10)) + "\n" +
            fixture("exec_answer.jsonl")
      expect(parse(out).structured_output).to eq("summary" => "`echo hi` exited with code 0 and printed `hi`.")
    end

    it "reads nothing from a missing or linked events file" do
      expect(described_class.parse(File.join(root, "none"), config.pattern(:sandbox)).usage).to eq(described_class::ZERO_USAGE)
      File.binwrite(File.join(root, "real.jsonl"), fixture("exec_answer.jsonl"))
      File.symlink(File.join(root, "real.jsonl"), File.join(root, "link.jsonl"))
      expect(described_class.parse(File.join(root, "link.jsonl"), config.pattern(:sandbox)).had_model_output).to be false
    end
  end

  describe "guards" do
    it "rejects bad arguments before codex starts" do
      expect { runner.call(paths, turn: 0, timeout: 60) }.to raise_error(ArgumentError)
      expect { runner.call(paths, turn: 1, timeout: 0) }.to raise_error(ArgumentError)
      [ "x; rm -rf /", "8f9764d0-8b1c", "--dangerously-bypass-approvals-and-sandbox", nil ].each do |id|
        expect { runner.resume(paths, turn: 1, timeout: 60, conversation_id: id, message: "m") }
          .to raise_error(ArgumentError, /conversation id/)
      end
      expect { runner.resume(paths, turn: 1, timeout: 60, conversation_id: thread_id, message: "") }
        .to raise_error(ArgumentError)
      expect(box.calls).to be_empty
    end

    it "rejects a message codex would take for an option, a NUL or a long one" do
      { "--full-auto" => /dash/, "a\0b" => /NUL/, "a" * 100_001 => /longer than/ }.each do |text, error|
        expect { runner.resume(paths, turn: 1, timeout: 60, conversation_id: thread_id, message: text) }
          .to raise_error(ArgumentError, error)
      end
      expect(box.calls).to be_empty
    end

    it "accepts a message at the limit" do
      runner.resume(paths, turn: 1, timeout: 60, conversation_id: thread_id, message: "a" * 100_000)
      expect(box.calls.size).to eq(1)
    end
  end

  describe "#prepare_home!" do
    it "raises the home's NoLogin without a login" do
      expect { runner.prepare_home! }.to raise_error(Triage::Processor::CodexHome::NoLogin)
    end

    it "checks the login and writes the config" do
      File.write(File.join(codex_home.path, "auth.json"), JSON.generate(tokens: { access_token: "a" * 30 }))
      expect(runner.prepare_home!).to be true
      expect(File.read(File.join(codex_home.path, "config.toml")))
        .to eq(File.read(Triage::Processor::CodexHome::CONFIG_PATH))
    end
  end

  it "delegates abort! and the model" do
    runner.abort!
    expect(box.aborted).to be true
    expect(runner.model).to eq(config.model)
    expect(runner.effort).to eq(config.effort)
  end

  it "has per turn usage, its name and the neutral result" do
    expect(runner.cumulative_usage?).to be(false)
    expect(runner.name).to eq("codex")
    expect(runner.refusal_ends_turn?).to be(false)
    expect(described_class::Result).to be(Triage::Processor::Turns::Result)
  end
end
