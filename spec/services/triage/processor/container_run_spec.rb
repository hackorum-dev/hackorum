require "rails_helper"

RSpec.describe Triage::Processor::ContainerRun do
  let(:dir) { Dir.mktmpdir }
  let(:out) { File.join(dir, "out") }
  let(:err) { File.join(dir, "err") }
  let(:killed) { [] }
  let(:kill) { ->(name) { killed << name } }
  let(:run) { described_class.new(engine: "none", poll: 0.05, kill_grace: 0.2, kill: kill) }
  let(:pids) { [] }

  before do
    allow(Process).to receive(:spawn).and_wrap_original do |orig, *args, **kw|
      orig.call(*args, **kw).tap { |pid| pids << pid }
    end
  end

  after do
    pids.each do |pid|
      Process.kill("KILL", -pid)
    rescue SystemCallError
      nil
    ensure
      begin
        Process.wait(pid, Process::WNOHANG)
      rescue SystemCallError
        nil
      end
    end
    FileUtils.remove_entry(dir)
  end

  def ruby(code)
    [ RbConfig.ruby, "-e", code ]
  end

  def call(code, timeout: 5, **opts)
    run.call(ruby(code), name: "c1", timeout:, out:, err:, **opts)
  end

  def gone?(pid)
    Process.kill(0, pid)
    false
  rescue Errno::ESRCH
    true
  end

  def wait_for_output(text)
    limit = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    until File.exist?(out) && File.read(out) == text
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > limit
      sleep 0.05
    end
    true
  end

  def abort_when_ready(runner = run)
    Thread.new { runner.abort! if wait_for_output("r\n") }
  end

  it "returns exit code and writes both outputs" do
    result = call('$stdout.write("o"); $stderr.write("e"); exit 3')
    expect(result.exit_code).to eq(3)
    expect(result.timed_out).to be(false)
    expect(result.aborted).to be(false)
    expect(File.read(out)).to eq("o")
    expect(File.read(err)).to eq("e")
    expect(killed).to be_empty
    expect(gone?(pids.first)).to be(true)
  end

  it "sets duration_s rounded to 0.1" do
    result = call("sleep 0.3")
    expect(result.duration_s).to be_between(0.3, 3.0)
    expect(result.duration_s).to eq(result.duration_s.round(1))
  end

  it "ends a child past the timeout and kills the container by name" do
    result = call("sleep 30", timeout: 1)
    expect(result.timed_out).to be(true)
    expect(result.aborted).to be(false)
    expect(killed).to eq([ "c1" ])
    expect(gone?(pids.first)).to be(true)
  end

  it "kills a child that ignores TERM after the grace and kills the container again" do
    abort_when_ready
    result = call('trap("TERM") {}; $stdout.sync = true; puts "r"; sleep 30', timeout: 20)
    expect(result.aborted).to be(true)
    expect(result.exit_code).to eq(128 + Signal.list["KILL"])
    expect(result.duration_s).to be < 10
    expect(killed).to eq([ "c1", "c1" ])
    expect(gone?(pids.first)).to be(true)
  end

  it "reports 128 + signal for a signalled child" do
    result = call('Process.kill("KILL", $$); sleep 5')
    expect(result.exit_code).to eq(128 + Signal.list["KILL"])
    expect(result.timed_out).to be(false)
  end

  it "ends a running call on abort!" do
    Thread.new { sleep 1; run.abort! }
    result = call("sleep 30")
    expect(result.aborted).to be(true)
    expect(result.timed_out).to be(false)
    expect(killed).to eq([ "c1" ])
    expect(gone?(pids.first)).to be(true)
  end

  it "returns aborted without spawning after an earlier abort!" do
    run.abort!
    result = call("File.write(#{(dir + '/spawned').inspect}, 'x')")
    expect(result.aborted).to be(true)
    expect(result.exit_code).to be_nil
    expect(File.exist?(File.join(dir, "spawned"))).to be(false)
    expect(pids).to be_empty
  end

  it "does not report a finished run as aborted when abort! comes later" do
    result = call("exit 0")
    run.abort!
    expect(result.exit_code).to eq(0)
    expect(result.aborted).to be(false)
    expect(call("exit 0").aborted).to be(true)
  end

  it "lets aborted win over timed out" do
    runner = nil
    sleeper = ->(_) { runner.abort!; sleep 0.5 }
    runner = described_class.new(engine: "none", kill_grace: 0.2, kill: kill, sleeper:)
    result = runner.call(ruby("sleep 30"), name: "c1", timeout: 0.3, out:, err:)
    expect(result.aborted).to be(true)
    expect(result.timed_out).to be(false)
  end

  [ :raise, :false ].each do |kind|
    it "ignores a kill lambda that #{kind == :raise ? 'raises' : 'returns false'}" do
      bad = kind == :raise ? ->(_) { raise "boom" } : ->(_) { false }
      runner = described_class.new(engine: "none", poll: 0.05, kill_grace: 0.2, kill: bad)
      result = runner.call(ruby("sleep 30"), name: "c1", timeout: 1, out:, err:)
      expect(result.timed_out).to be(true)
      expect(gone?(pids.first)).to be(true)
    end
  end

  [ nil, 0, -1, "5" ].each do |timeout|
    it "rejects timeout #{timeout.inspect} without spawning" do
      marker = File.join(dir, "marker")
      expect { call("File.write(#{marker.inspect}, 'x')", timeout:) }.to raise_error(ArgumentError)
      expect(File.exist?(marker)).to be(false)
      expect(pids).to be_empty
    end
  end

  it "cleans up the child and the container when the wait raises" do
    runner = described_class.new(engine: "none", poll: 0.05, kill: kill, sleeper: ->(_) { raise Interrupt })
    expect { runner.call(ruby("sleep 30"), name: "c1", timeout: 30, out:, err:) }.to raise_error(Interrupt)
    expect(killed).to eq([ "c1" ])
    expect(gone?(pids.first)).to be(true)
  end

  it "raises Errno::ENOENT for a missing executable" do
    expect { run.call([ "/nonexistent/engine" ], name: "c1", timeout: 1, out:, err:) }.to raise_error(Errno::ENOENT)
  end

  it "reads stdin from the given file" do
    path = File.join(dir, "in")
    File.write(path, "hello")
    call("$stdout.write($stdin.read)", stdin: path)
    expect(File.read(out)).to eq("hello")
  end

  it "returns from the default kill lambda for a command that exits at once" do
    expect(described_class.new(engine: "true").instance_variable_get(:@kill).call("x")).to be(true)
  end
end
