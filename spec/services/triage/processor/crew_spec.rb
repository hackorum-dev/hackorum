require "rails_helper"
require "tmpdir"

RSpec.describe Triage::Processor::Crew do
  subject(:crew) { described_class.new }

  def together(count)
    gate = Thread::Queue.new
    threads = Array.new(count) { |i| Thread.new { gate.pop; yield i } }
    count.times { gate << :go }
    threads.map(&:value)
  end

  it "keeps the drain flag it is given and has its own stop flag" do
    drain = Lineage::Processor::StopFlag.new
    crew = described_class.new(drain:)
    expect(crew.drain).to be(drain)
    expect(crew.stop).to be_a(Lineage::Processor::StopFlag).and(have_attributes(set?: false))
    expect(crew.stop).not_to be(drain)
  end

  it "counts per name and resets one name" do
    expect([ crew.bump(:refusals), crew.bump(:refusals), crew.bump(:failures) ]).to eq([ 1, 2, 1 ])
    expect(crew.reset(:refusals)).to eq(0)
    expect([ crew.bump(:refusals), crew.bump(:failures) ]).to eq([ 1, 2 ])
  end

  it "is first once per key" do
    expect([ crew.first?(:notice), crew.first?(:notice) ]).to eq([ true, false ])
    expect([ crew.first?([ :waiting, "7" ]), crew.first?([ :waiting, "8" ]), crew.first?([ :waiting, "7" ]) ])
      .to eq([ true, true, false ])
  end

  it "is first for exactly one of 8 threads" do
    expect(together(8) { crew.first?(:notice) }.count(true)).to eq(1)
  end

  it "runs a once block for one of 4 threads and gives all of them its value" do
    runs = Thread::Queue.new
    values = together(4) { crew.once(:sandbox) { runs << 1; sleep 0.05; :holds } }
    expect(values).to eq([ :holds ] * 4)
    expect(runs.size).to eq(1)
  end

  it "runs a once block again after it raised, and keeps the value of the one that did not" do
    expect { crew.once(:sandbox) { raise "boom" } }.to raise_error(RuntimeError, "boom")
    expect(crew.once(:sandbox) { :second }).to eq(:second)
    expect(crew.once(:sandbox) { :third }).to eq(:second)
  end

  it "never overlaps exclusive blocks" do
    log = Thread::Queue.new
    values = together(2) { |i| crew.exclusively { log << [ :enter, i ]; sleep 0.05; log << [ :leave, i ]; i } }
    expect(values).to eq([ 0, 1 ])
    entries = Array.new(log.size) { log.pop }
    expect(entries.each_slice(2).map { |(a, i), (b, j)| [ a, b, i == j ] }).to eq([ [ :enter, :leave, true ] ] * 2)
  end

  it "tells the dirs in use by their expanded path" do
    dir = File.join(Dir.tmpdir, "root", "jobs", "7", "42")
    other_form = "#{dir}/../#{File.basename(dir)}"
    crew.use(dir)
    expect(crew.in_use?(other_form)).to be(true)
    expect(crew.in_use?(File.dirname(dir))).to be(false)
    crew.release(other_form)
    expect(crew.in_use?(dir)).to be(false)

    crew.use(other_form)
    expect(crew.in_use?(dir)).to be(true)
  end
end
