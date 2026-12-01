require "rails_helper"
require "tmpdir"

RSpec.describe Triage::Processor::Uploads do
  Out = Struct.new(:matrix, :points, :bisect)

  let(:root) { Dir.mktmpdir("uploads") }
  let(:paths) { Triage::Processor::Paths.new(root: root, topic_id: 5, run_id: "r1").create! }
  let(:config) { Triage::Processor::Config.load }
  let(:uploads) { described_class.new(config: config) }
  let(:own) { { "test" => { "reused_from" => nil } } }
  let(:outcome) { Out.new(nil, nil, nil) }

  after { FileUtils.rm_rf(root) }

  def put(rel, body = "x", base: paths.job_dir)
    path = File.join(base, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, body)
    path
  end

  def verified(rel, body = "x")
    put(rel, body, base: Triage::Processor::Verifier.verified_dir(paths))
  end

  def verified_logs = File.join(Triage::Processor::Verifier.verified_dir(paths), "logs")

  def matrix_of(cells)
    { "cells" => cells.to_h { |t, (o, log)| [ t, { "outcome" => o, "log" => log } ] } }
  end

  def agent_logs(turn: 2)
    put("events-#{turn}.jsonl", "e", base: paths.ctl_dir)
    put("stderr-#{turn}.txt", "s", base: paths.ctl_dir)
    put("proxy/proxy.log", "p", base: paths.ctl_dir)
  end

  def collect(result = own, out = outcome, turn: 2, with: uploads)
    with.collect(paths, result, out, last_turn: turn).tap do |files|
      expect(files.keys).to all(satisfy { |n| Triage::Ingestor.upload_name?(n) })
      expect(files.values).to all(start_with("/"))
    end
  end

  it "collects the set of an own test in order" do
    %w[test.json test.patch debug.patch matrix.json points.json bisect.json].each { |f| verified(f) }
    put("custom_builds.json")
    verified("logs/17-debug.txt")
    agent_logs
    out = Out.new(matrix_of("17/debug" => [ "pass", "logs/17-debug.txt" ]), { "a" => 1 }, { "b" => 2 })
    files = collect(own, out)
    expect(files.keys).to eq(%w[test.json test.patch debug.patch matrix.json points.json bisect.json custom_builds.json
                                logs/17-debug.txt logs/agent-events.txt logs/agent-stderr.txt logs/proxy.txt])
    verified_dir = File.realpath(Triage::Processor::Verifier.verified_dir(paths))
    expect(files.slice(*%w[test.json test.patch debug.patch matrix.json points.json bisect.json logs/17-debug.txt]).values)
      .to all(start_with("#{verified_dir}/"))
    expect(files["custom_builds.json"]).to eq(File.join(File.realpath(paths.job_dir), "custom_builds.json"))
    expect(files["logs/agent-events.txt"]).to eq(File.join(File.realpath(paths.ctl_dir), "events-2.jsonl"))
  end

  it "takes test and proof files from the verified dir, never from the job dir" do
    %w[test/test.json test.patch debug.patch matrix.json points.json bisect.json].each { |f| put(f, "agent") }
    verified("test.patch", "packed")
    verified("matrix.json", "measured")
    files = collect(own, Out.new({ "cells" => {} }, { "a" => 1 }, { "b" => 2 }))
    expect(files.keys).to eq(%w[test.patch matrix.json])
    expect(files.values.map { |path| File.read(path) }).to eq(%w[packed measured])
  end

  it "takes cell logs from the verified dir, never from the job dir" do
    put("logs/17-debug.txt", "rewritten later")
    put("logs/18-debug.txt", "never verified")
    verified("logs/17-debug.txt", "measured")
    cells = { "17/debug" => [ "fail", "logs/17-debug.txt" ], "18/debug" => [ "fail", "logs/18-debug.txt" ] }
    files = collect(own, Out.new(matrix_of(cells), nil, nil))
    expect(files.keys).to eq(%w[logs/17-debug.txt])
    expect(File.read(files["logs/17-debug.txt"])).to eq("measured")
  end

  it "leaves out optional files that are missing" do
    verified("test.json")
    expect(collect.keys).to eq(%w[test.json])
  end

  it "uploads no test files for a reused test" do
    %w[test.json test.patch debug.patch matrix.json].each { |f| verified(f) }
    out = Out.new({ "cells" => {} }, nil, nil)
    expect(collect({ "test" => { "reused_from" => 9 } }, out).keys).to eq(%w[matrix.json])
  end

  it "uploads a verified proof file only when the outcome has it" do
    %w[matrix.json points.json bisect.json].each { |f| verified(f) }
    expect(collect(own, Out.new({ "cells" => {} }, nil, nil)).keys).to eq(%w[matrix.json])
  end

  it "uploads only the agent logs without a test" do
    agent_logs
    verified("test.json")
    expect(collect({ "test" => nil }).keys).to eq(%w[logs/agent-events.txt logs/agent-stderr.txt logs/proxy.txt])
  end

  it "leaves out agent logs that are empty or missing" do
    put("events-2.jsonl", "", base: paths.ctl_dir)
    put("stderr-2.txt", "s", base: paths.ctl_dir)
    expect(collect.keys).to eq(%w[logs/agent-stderr.txt])
  end

  it "uses the last turn for events and stderr" do
    agent_logs(turn: 1)
    expect(collect(own, outcome, turn: 1).keys).to include("logs/agent-events.txt")
    expect(collect(own, outcome, turn: 3).keys).to eq(%w[logs/proxy.txt])
  end

  it "puts logs of cells that did not pass first, sorted by target" do
    cells = { "16/a" => [ "pass", "logs/16-a.txt" ], "15/b" => [ "fail", "logs/15-b.txt" ],
              "14/c" => [ "pass", "logs/14-c.txt" ], "17/d" => [ "crash", "logs/17-d.txt" ] }
    cells.each_value { |(_, log)| verified(log) }
    out = Out.new(matrix_of(cells), nil, nil)
    expect(collect(own, out).keys).to eq(%w[logs/15-b.txt logs/17-d.txt logs/14-c.txt logs/16-a.txt])
  end

  it "never exceeds 40 files with 60 failing cells and a raised cap" do
    cells = (1..60).to_h { |i| [ format("v%02d/x", i), [ "fail", format("logs/v%02d-x.txt", i) ] ] }
    cells.each_value { |(_, log)| verified(log) }
    agent_logs
    %w[test.json test.patch debug.patch matrix.json].each { |f| verified(f) }
    put("custom_builds.json")
    raised = Triage::Processor::Config.new(YAML.safe_load_file(Triage::Processor::Config::DEFAULT_PATH).transform_keys(&:to_sym).merge(max_log_files: 100))
    files = collect(own, Out.new(matrix_of(cells), nil, nil), with: described_class.new(config: raised))
    expect(files.size).to eq(40)
    expect(files.keys.last(3)).to eq(%w[logs/agent-events.txt logs/agent-stderr.txt logs/proxy.txt])
  end

  it "caps logs at max_log_files including the agent logs" do
    cells = (1..40).to_h { |i| [ format("v%02d/x", i), [ "fail", format("logs/v%02d-x.txt", i) ] ] }
    cells.each_value { |(_, log)| verified(log) }
    agent_logs
    files = collect(own, Out.new(matrix_of(cells), nil, nil))
    expect(files.keys.count { |n| n.start_with?("logs/") }).to eq(config.max_log_files)
  end

  it "skips unusable cell logs" do
    verified("logs/ok.txt")
    cells = { "a/1" => [ "fail", "../../etc/passwd" ], "a/2" => [ "fail", "/etc/passwd" ],
              "a/3" => [ "fail", "logs/a b.txt" ], "a/4" => [ "fail", nil ], "a/5" => [ "fail", "" ],
              "a/6" => [ "fail", "logs/missing.txt" ], "a/7" => [ "fail", "logs/ok.txt" ] }
    expect(collect(own, Out.new(matrix_of(cells), nil, nil)).keys).to eq(%w[logs/ok.txt])
  end

  it "takes no cell logs without a matrix" do
    verified("logs/a.txt")
    expect(collect.keys).to eq([])
  end

  it "does not let a cell log shadow an agent log name" do
    verified("logs/agent-events.txt", "fake")
    cells = { "a/1" => [ "fail", "logs/agent-events.txt" ] }
    expect(collect(own, Out.new(matrix_of(cells), nil, nil)).keys).to eq([])
  end

  it "ignores a symlink inside the verified logs/" do
    elsewhere = put("secret", "s", base: root)
    FileUtils.mkdir_p(File.join(verified_logs))
    File.symlink(elsewhere, File.join(verified_logs, "a.txt"))
    cells = { "a/1" => [ "fail", "logs/a.txt" ] }
    expect(collect(own, Out.new(matrix_of(cells), nil, nil)).keys).to eq([])
  end

  it "ignores a verified logs dir that is a symlink" do
    other = File.join(root, "other")
    put("a.txt", "x", base: other)
    FileUtils.mkdir_p(Triage::Processor::Verifier.verified_dir(paths))
    File.symlink(other, verified_logs)
    cells = { "a/1" => [ "fail", "logs/a.txt" ] }
    expect(collect(own, Out.new(matrix_of(cells), nil, nil)).keys).to eq([])
  end

  it "ignores a verified dir that is a symlink" do
    other = File.join(root, "other")
    put("test.json", "{}", base: other)
    File.symlink(other, Triage::Processor::Verifier.verified_dir(paths))
    expect(collect.keys).to eq([])
  end

  it "ignores symlinked files in the verified dir" do
    elsewhere = put("secret", "s", base: root)
    FileUtils.mkdir_p(Triage::Processor::Verifier.verified_dir(paths))
    File.symlink(elsewhere, File.join(Triage::Processor::Verifier.verified_dir(paths), "matrix.json"))
    expect(collect(own, Out.new({ "cells" => {} }, nil, nil)).keys).to eq([])
  end

  it "ignores a symlinked agent log" do
    elsewhere = put("secret", "s", base: root)
    File.symlink(elsewhere, paths.events(2))
    expect(collect.keys).to eq([])
  end

  it "leaves out a non-log file over the size cap without raising" do
    verified("matrix.json", "a" * (Triage::Ingestor::MAX_FILE_BYTES + 1))
    verified("test.patch", "a" * Triage::Ingestor::MAX_FILE_BYTES)
    files = collect(own, Out.new({ "cells" => {} }, nil, nil))
    expect(files.keys).to eq(%w[test.patch])
  end

  it "uploads a tail copy of a large agent log, as much as the server keeps" do
    big = Random.new(1).bytes(1024 * 1024)
    put("events-2.jsonl", big, base: paths.ctl_dir)
    path = collect["logs/agent-events.txt"]
    tail = Triage::Ingestor::MAX_LOG_BYTES
    expect(path).to eq(File.join(paths.ctl_dir, "upload", "logs_agent-events.txt"))
    expect(File.size(path)).to eq(tail)
    expect(File.binread(path)).to eq(big.byteslice(-tail, tail))
    expect(File.stat(File.dirname(path)).mode & 0o777).to eq(0o700)
  end

  it "recreates the upload dir fresh" do
    FileUtils.mkdir_p(File.join(paths.ctl_dir, "upload"))
    File.write(File.join(paths.ctl_dir, "upload", "stale"), "x")
    put("stderr-2.txt", "a" * (Triage::Ingestor::MAX_LOG_BYTES + 1), base: paths.ctl_dir)
    collect
    expect(Dir.children(File.join(paths.ctl_dir, "upload"))).to eq(%w[logs_agent-stderr.txt])
  end

  it "ignores a hard link in the verified logs/" do
    outside = put("secret", "s", base: root)
    FileUtils.mkdir_p(verified_logs)
    File.link(outside, File.join(verified_logs, "x.txt"))
    cells = { "a/1" => [ "fail", "logs/x.txt" ] }
    expect(collect(own, Out.new(matrix_of(cells), nil, nil)).keys).to eq([])
  end

  it "ignores a FIFO at a log name without blocking" do
    FileUtils.mkdir_p(verified_logs)
    File.mkfifo(File.join(verified_logs, "f.txt"))
    cells = { "a/1" => [ "fail", "logs/f.txt" ] }
    files = Timeout.timeout(5) { collect(own, Out.new(matrix_of(cells), nil, nil)) }
    expect(files.keys).to eq([])
  end

  it "ignores a symlinked custom_builds.json" do
    File.symlink(put("secret", "s", base: root), File.join(paths.job_dir, "custom_builds.json"))
    expect(collect.keys).to eq([])
  end

  it "survives a matrix whose cells are not a hash" do
    expect(collect(own, Out.new({ "cells" => [ 1 ] }, nil, nil)).keys).to eq([])
  end

  it "survives a cell whose log is not a string" do
    cells = { "a/1" => [ "fail", 5 ], "a/2" => [ "fail", [ "logs/a.txt" ] ] }
    expect(collect(own, Out.new(matrix_of(cells), nil, nil)).keys).to eq([])
  end
end
