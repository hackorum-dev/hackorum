require "rails_helper"

RSpec.describe Triage::Processor::Fleet do
  let(:crew) { Triage::Processor::Crew.new }
  let(:said) { Queue.new }
  let(:say) { ->(line) { said << line } }
  let(:claim) { Struct.new(:topic_id, :run_id) }

  def outcome(kind, run: 42, **rest)
    Lineage::Processor::Worker::Outcome.new(kind:, claim: claim.new(7, run), status: "done", duration_s: 12.0, error: nil, **rest)
  end

  def lines = Array.new(said.size) { said.pop }

  let(:fake_worker) do
    crew = self.crew
    Class.new do
      attr_reader :calls

      def initialize(crew, steps)
        @crew = crew
        @steps = steps
        @calls = 0
      end

      def run_one
        return Lineage::Processor::Worker::Outcome.new(kind: :stopped) if @crew.drain.set?

        @calls += 1
        step = @steps.respond_to?(:call) ? @steps : @steps.shift
        step.respond_to?(:call) ? step.call : step
      end
    end.then { |k| ->(steps) { k.new(crew, steps) } }
  end

  let(:fake_wiring) do
    Class.new do
      attr_reader :renews, :set

      def initialize
        @renews = 0
        box = Struct.new(:aborts) { def abort! = self.aborts += 1 }.new(0)
        @set = Struct.new(:box).new(box)
      end

      def renew! = @renews += 1
    end
  end

  def lane(steps)
    Triage::Processor::Fleet::Lane.new(worker: fake_worker.call(steps), wiring: fake_wiring.new)
  end

  def empty = Lineage::Processor::Worker::Outcome.new(kind: :empty)

  it "runs every lane until its worker ends and counts done jobs" do
    lanes = Array.new(2) { lane([ outcome(:done), outcome(:done), empty ]) }
    expect(described_class.new(lanes:, crew:, say:).run).to eq(4)
    expect(lanes.map { |l| l.wiring.renews }).to eq([ 3, 3 ])
  end

  it "stops claiming at the limit across lanes" do
    lanes = Array.new(2) { lane(-> { outcome(:done) }) }
    expect(described_class.new(lanes:, crew:, say:, limit: 3).run).to eq(3)
    expect(lanes.sum { |l| l.worker.calls }).to eq(3)
  end

  it "says each outcome as today" do
    refused = Lineage::Processor::Worker::Outcome.new(kind: :refused, claim: claim.new(7, 43), error: "gone\nmore")
    lanes = [ lane([ outcome(:done), refused, empty ]) ]
    described_class.new(lanes:, crew:, say:).run
    expect(lines).to eq([ "[1] topic 7 run 42: done 12s ", "refused topic 7 run 43: gone" ])
  end

  it "drains the crew when a worker raises and says so" do
    lanes = [ lane([ -> { raise "boom" } ]), lane([ empty ]) ]
    expect(described_class.new(lanes:, crew:, say:).run).to eq(0)
    expect(crew.drain).to be_set
    expect(lines).to include("worker 0: RuntimeError: boom")
  end

  it "aborts the box of every lane" do
    lanes = Array.new(2) { lane([]) }
    described_class.new(lanes:, crew:, say:).abort!
    expect(lanes.map { |l| l.wiring.set.box.aborts }).to eq([ 1, 1 ])
  end

  describe ".lanes" do
    let(:config) { Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, {}) }
    let(:built) { [] }
    let(:build) do
      lambda do |stop:, say:|
        built << { stop:, say: }
        set = Struct.new(:client, :root, :sandbox_check, :runner, :quota, :job_factory).new(nil, "/r", nil, nil, nil, nil)
        Struct.new(:set, :runner, :quota, :job_factory).new(set, nil, nil, -> { })
      end
    end

    def lanes(count)
      described_class.lanes(count:, crew:, say:, worker_name: "box", build:, config:, lock: Triage::Box::Lock::Held)
    end

    def ivar(lane, name) = lane.worker.instance_variable_get(name)

    it "gives each worker the drain flag and each job set the stop flag" do
      result = lanes(2)
      expect(result.map { |l| ivar(l, :@stop) }).to all(equal(crew.drain))
      expect(built.map { |b| b[:stop] }).to all(equal(crew.stop))
      expect(crew.stop).not_to equal(crew.drain)
    end

    it "keeps the plain name and say with one lane" do
      lane = lanes(1).first
      expect(ivar(lane, :@worker_name)).to eq("box")
      expect(built.first[:say]).to equal(say)
      expect(ivar(lane, :@say)).to equal(say)
    end

    it "numbers the workers and prefixes their lines with more lanes" do
      result = lanes(3)
      expect(result.map { |l| ivar(l, :@worker_name) }).to eq(%w[box-0 box-1 box-2])
      ivar(result[1], :@say).call("hello")
      built[2][:say].call("there")
      expect(lines).to eq([ "w1: hello", "w2: there" ])
    end
  end
end
