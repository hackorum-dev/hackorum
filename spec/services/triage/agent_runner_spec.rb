require "rails_helper"

RSpec.describe Triage::AgentRunner do
  # a variant whose events file holds one JSON object with the fields of its parse
  let(:runner_class) do
    Class.new(described_class) do
      const_set(:NAME, "fake")
      const_set(:CONVERSATION, "chat")
      const_set(:CONVERSATION_ID, /\Ac-\d+\z/)
      const_set(:HOME_ENV, "CODEX_HOME")
      const_set(:READ_BY, %w[AGENTS.md .git])
      const_set(:Parsed, Struct.new(:conversation_id, :structured_output, :usage, :had_model_output, :denials, :commands,
                                    :error, :sandbox, keyword_init: true))

      def command(paths, argument, conversation_id: nil) = [ "fake", paths.run_id, *conversation_id, argument ]

      private

      def parse(events)
        data = {}
        Triage::Processor::Turns.each_event(events) { |event| data = event }
        self.class::Parsed.new(
          conversation_id: data["id"], structured_output: data["answer"], usage: { input_tokens: data["tokens"].to_i },
          had_model_output: !data["answer"].nil?, denials: data["denied"].to_i, commands: data["commands"].to_i,
          error: data["error"], sandbox: data["sandbox"]
        )
      end

      def own_failure(parsed) = parsed.sandbox ? [ "sandbox", "sandboxed" ] : nil

      def unanswered(ran, parsed, stderr)
        return [ "agent", "no structured output" ] if ran.exit_code == 0 && parsed.error.nil?

        [ kind_of(parsed.error.to_s), message_of(ran, parsed, stderr) ]
      end

      def error_message(parsed) = parsed.error.presence
    end
  end
  let(:root) { File.realpath(Dir.mktmpdir) }
  let(:paths) { Triage::Processor::Paths.new(root:, topic_id: "t1", run_id: "r1").create! }
  let(:config) { Triage::Processor::Config.load }
  let(:home) { Struct.new(:path, :logins) { def ensure_login! = self.logins += 1 }.new(File.join(root, "home"), 0) }
  let(:box) { TriageFakes::Box.new }
  let(:runner) { runner_class.new(config:, box:, home:) }
  let(:schema) { '{"type":"object"}' }
  let(:job_schema) { File.join(paths.job_dir, "result.schema.json") }

  before do
    File.write(Triage::Processor::Unpacker.schema_copy(paths), schema)
    File.write(job_schema, schema)
  end

  after { FileUtils.rm_rf(root) }

  def events(**fields) = "#{JSON.generate(fields)}\n"

  def turn(step = events(answer: { "a" => 1 }), resume: nil, timeout: 600)
    box.push(step)
    return runner.call(paths, turn: 1, timeout:) unless resume

    runner.resume(paths, turn: 2, timeout:, conversation_id: resume, message: "go on")
  end

  it "runs a turn in the box with the prompt and its time, and returns what the events said" do
    result = turn({ out: events(id: "c-1", answer: { "a" => 1 }, tokens: 7, denied: 2, commands: 3), duration_s: 9.5 })
    call = box.calls.first
    expect(call).to include(
      name: "triage-r1-1", timeout: 720, home: home.path, home_env: "CODEX_HOME", out: paths.events(1),
      err: paths.stderr(1), proxy_dir: paths.proxy_dir, job_dir: paths.job_dir, env_file: paths.env_file
    )
    expect(call[:cmd]).to eq([ "fake", "r1", "Your working directory is #{paths.job_dir}. " \
                                            "#{Triage::Processor::Turns::INSTRUCTIONS} This turn has 10 minutes." ])
    expect(result).to have_attributes(
      failure_kind: nil, error_message: nil, exit_code: 0, duration_s: 9.5, command: call[:cmd], conversation_id: "c-1",
      structured_output: { "a" => 1 }, usage: { input_tokens: 7 }, had_model_output: true, denied: 2, commands: 3
    )
  end

  it "resumes the conversation it was asked for with the message, keeping that id" do
    result = turn(events(answer: { "a" => 1 }), resume: "c-7", timeout: 90)
    expect(box.calls.first).to include(name: "triage-r1-2", timeout: 210, cmd: [ "fake", "r1", "c-7", "go on" ])
    expect(result.conversation_id).to eq("c-7")
  end

  it "fails a resumed turn that started another conversation, keeping the one it was asked for" do
    result = turn(events(id: "c-8", answer: { "a" => 1 }), resume: "c-7")
    expect(result).to have_attributes(failure_kind: "agent", conversation_id: "c-7",
                                      error_message: "fake started a new chat c-8 instead of resuming c-7")
  end

  it "removes what the CLI reads and restores the schema before the box starts, on a call and on a resume" do
    outside = File.join(root, "outside")
    FileUtils.mkdir_p(outside)
    File.write(File.join(outside, "keep"), "keep")
    plant = lambda do
      File.write(File.join(paths.job_dir, "AGENTS.md"), "x")
      FileUtils.rm_rf(File.join(paths.job_dir, ".git"))
      File.symlink(outside, File.join(paths.job_dir, ".git"))
      File.unlink(job_schema)
      File.symlink(File.join(outside, "keep"), job_schema)
    end
    plant.call
    turn
    plant.call
    turn(resume: "c-1")
    expect(box.entries).to eq([ %w[result.schema.json] ] * 2)
    expect(box.schemas).to eq([ schema ] * 2)
    expect(File.read(File.join(outside, "keep"))).to eq("keep")
  end

  it "rejects bad arguments before the box starts" do
    expect { runner.call(paths, turn: 0, timeout: 60) }.to raise_error(ArgumentError, /turn/)
    expect { runner.call(paths, turn: 1, timeout: 0) }.to raise_error(ArgumentError, /timeout/)
    [ "c-1; rm -rf /", "--c-1", nil ].each do |id|
      expect { runner.resume(paths, turn: 1, timeout: 60, conversation_id: id, message: "m") }
        .to raise_error(ArgumentError, /conversation id/)
    end
    { "" => /non-empty/, nil => /non-empty/, "a\0b" => /NUL/, "a" * 100_001 => /longer than/ }.each do |text, error|
      expect { runner.resume(paths, turn: 1, timeout: 60, conversation_id: "c-1", message: text) }
        .to raise_error(ArgumentError, error)
    end
    expect(box.calls).to be_empty
    box.push(events)
    runner.resume(paths, turn: 1, timeout: 60, conversation_id: "c-1", message: "a" * 100_000)
    expect(box.calls.size).to eq(1)
  end

  describe "the failure kind" do
    it "puts an abort first, then the variant's own failure, then a timeout" do
      answered = events(answer: { "a" => 1 }, sandbox: true)
      expect(turn({ out: answered, aborted: true, exit_code: nil }).failure_kind).to eq("aborted")
      expect(turn({ out: answered, timed_out: true, exit_code: 137 }).failure_kind).to eq("sandbox")
      result = turn({ out: events(answer: { "a" => 1 }), timed_out: true, exit_code: 137 })
      expect(result).to have_attributes(failure_kind: "timeout", error_message: "fake did not finish within 720s")
    end

    it "takes an answer only with exit 0" do
      expect(turn({ out: events(answer: { "a" => 1 }), exit_code: 1 }).failure_kind).to eq("agent")
      expect(turn(events(id: "c-1")).failure_kind).to eq("agent")
    end

    it "takes the first of refused, sandbox, auth, usage_limit, capacity that the error text matches" do
      {
        "flagged for possible cybersecurity risk, sandbox, unauthorized" => "refused",
        "bwrap: 401 Unauthorized" => "sandbox",
        "Unauthorized and usage limit" => "auth",
        "usage limit, 503 Service Unavailable" => "usage_limit",
        "Server is busy" => "capacity",
        "model blew up" => "agent"
      }.each do |text, kind|
        expect(turn({ out: events(error: text), exit_code: 1 }).failure_kind).to eq(kind), text
      end
    end

    it "says the error, else the stderr tail, else the exit status, cut and clean" do
      expect(turn({ out: events(error: "e" * 9000), exit_code: 1 }).error_message).to eq("e" * 4000)
      message = turn({ out: events(error: ""), err: "boom \xFF\xFE\0 more\n".b, exit_code: 3 }).error_message
      expect(message).to be_valid_encoding
      expect(message).to eq("boom \u{fffd}\u{fffd} more\n")
      expect(turn({ out: events(error: ""), exit_code: 1 }).error_message).to eq("fake failed (exit 1)")
      expect(turn({ out: events(error: ""), exit_code: nil }).error_message).to eq("fake failed (no exit status)")
    end
  end

  it "aborts the box and checks the login" do
    runner.abort!
    expect(box.aborted).to be true
    expect(runner.prepare_home!).to be true
    expect(home.logins).to eq(1)
  end
end
