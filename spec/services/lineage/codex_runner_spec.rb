require "rails_helper"

RSpec.describe Lineage::CodexRunner do
  around { |example| Dir.mktmpdir { |dir| @root = File.realpath(dir); example.run } }

  let(:root) { @root }
  let(:box) { TriageFakes::Box.new }
  let(:home) { Triage::Processor::CodexHome.new(root:) }
  let(:kind) { Lineage::Processor::Wiring::KINDS.fetch("lineage") }
  let(:paths) { Triage::Processor::Paths.new(root: File.join(root, "lineage"), topic_id: 3, run_id: 7).create! }
  let(:runner) { described_class.new(kind:, box:, home:, model: "m", effort: "low", timeout: 60, mirror: "/m/repo.git") }

  def events(*list) = list.map { |e| "#{JSON.generate(e)}\n" }.join
  def message(text) = { type: "item.completed", item: { type: "agent_message", text: } }
  def turn(input, cached, output)
    { type: "turn.completed", usage: { input_tokens: input, cached_input_tokens: cached, output_tokens: output } }
  end

  it "runs codex in the container with triage's sandbox and config, without a session" do
    box.push(events(message("{}")))
    result = runner.call(paths, attempt: 2)

    expect(box.calls.sole).to include(
      home: home.path, home_env: "CODEX_HOME", mirror: "/m/repo.git", timeout: 60, name: "triage-lineage-3-7-2",
      job_dir: paths.job_dir, proxy_dir: paths.proxy_dir, out: paths.events(2), err: paths.stderr(2),
      stdin: File.join(paths.job_dir, "README.md")
    )
    expect(result.command.first(2)).to eq(%w[codex exec])
    expect(result.command).to include("--ephemeral", "--ignore-rules", "-m", "m", 'model_reasoning_effort="low"',
                                      *Triage::CodexRunner.sandbox_options(home.path, paths.proxy_dir))
    expect(result.command.last).to eq(kind.prompt)
    expect(File.read(File.join(home.path, "config.toml"))).to eq(File.read(Triage::Processor::CodexHome::CONFIG_PATH))
  end

  it "takes the last message, the usage and nothing of the job dir" do
    box.push(lambda do |kw|
      File.write(File.join(kw[:job_dir], "result.json"), "planted")
      events(message("first"), turn(100, 30, 10), message('{"a":1}'), turn(50, 10, 5))
    end)
    result = runner.call(paths)

    expect(result).to have_attributes(exit_code: 0, timed_out: false, aborted: false, failure_kind: nil, error_message: nil,
                                      usage: { input_tokens: 150, cached_input_tokens: 40, output_tokens: 15 })
    expect(File.read(paths.result)).to eq('{"a":1}')
  end

  it "leaves no result of an earlier attempt when there is no message" do
    File.write(paths.result, "old")
    box.push(events(turn(1, 0, 0)))
    runner.call(paths)
    expect(File.exist?(paths.result)).to be(false)
  end

  it "uses the schema of the bundle, or the kind's" do
    box.push("", "")
    runner.call(paths)
    expect(box.schemas.last).to eq(File.read(kind.schema))

    File.write(File.join(paths.job_dir, "result.schema.json"), "{}")
    runner.call(paths)
    expect(box.schemas.last).to eq("{}")
  end

  it "names the failure" do
    failed = ->(text) { events({ type: "turn.failed", error: { message: text } }) }
    box.push({ out: failed.call("You hit your usage limit"), exit_code: 1 }, { out: failed.call("Model is at capacity"), exit_code: 1 },
             { out: events({ type: "error", message: "boom" }), exit_code: 1 }, { timed_out: true, exit_code: 137 },
             { aborted: true, exit_code: 137 })
    results = Array.new(5) { runner.call(paths) }
    expect(results.map(&:failure_kind)).to eq(%w[usage_limit capacity codex timeout aborted])
    expect(results[2].error_message).to eq("boom")
  end

  it "passes an abort to its box" do
    runner.abort!
    expect(box.aborted).to be(true)
  end

  it "reads a stderr tail" do
    File.write(paths.stderr(1), Array.new(50) { |i| "line #{i}\n" }.join + "\xff")
    tail = described_class.stderr_tail(paths.stderr(1))
    expect(tail).to start_with("line 31\n").and be_valid_encoding
    expect(described_class.stderr_tail(paths.stderr(9))).to eq("")
  end
end
