require "rails_helper"

RSpec.describe BotGuard::Slots do
  let(:settings) { BotGuard::Settings.from_env({}, max_threads: 5) }
  subject(:slots) { described_class.new(settings) }

  it "admits two untrusted, sheds the third" do
    expect(slots.acquire(:untrusted, low: false)).to be_present
    expect(slots.acquire(:untrusted, low: false)).to be_present
    expect(slots.acquire(:untrusted, low: false)).to be_nil
  end

  it "keeps a low slot" do
    expect(slots.acquire(:untrusted, low: true)).to be_present
    expect(slots.acquire(:untrusted, low: true)).to be_nil
    expect(slots.acquire(:untrusted, low: false)).to be_present
  end

  it "reserves a thread for members" do
    4.times { expect(slots.acquire(:regular, low: false)).to eq(:regular) }
    expect(slots.acquire(:regular, low: false)).to be_nil
    expect(slots.acquire(:member, low: false)).to eq(:member)
  end

  it "names the full pool" do
    expect(slots.acquire_with_reason(:untrusted, low: true)).to eq([ :low, nil ])
    expect(slots.acquire_with_reason(:untrusted, low: true)).to eq([ nil, "low_cap" ])
    expect(slots.acquire_with_reason(:untrusted, low: false)).to eq([ :untrusted, nil ])
    expect(slots.acquire_with_reason(:untrusted, low: false)).to eq([ nil, "untrusted_cap" ])
    2.times { slots.acquire(:regular, low: false) }
    expect(slots.acquire_with_reason(:regular, low: false)).to eq([ nil, "nonmember_cap" ])
    expect(slots.acquire_with_reason(:untrusted, low: true)).to eq([ nil, "nonmember_cap" ])
    expect(slots.acquire_with_reason(:member, low: false)).to eq([ :member, nil ])
  end

  it "frees on release" do
    tokens = 2.times.map { slots.acquire(:untrusted, low: false) }
    expect(slots.acquire(:untrusted, low: false)).to be_nil
    slots.release(tokens.pop)
    token = slots.acquire(:untrusted, low: false)
    expect(token).to be_present
    slots.release(token)
    slots.release(tokens.pop)
    expect(slots.counts).to eq(nonmember: 0, untrusted: 0, low: 0, visitors: 0)
  end

  it "does not count members" do
    slots.release(slots.acquire(:member, low: false))
    expect(slots.counts).to eq(nonmember: 0, untrusted: 0, low: 0, visitors: 0)
  end

  it "is thread safe" do
    max = { nonmember: 0, untrusted: 0, low: 0, visitors: 0 }
    lock = Mutex.new
    threads = 20.times.map do |i|
      Thread.new do
        1000.times do
          tier, low, visitor = [ [ :regular, false ], [ :untrusted, false ], [ :untrusted, true ], [ :regular, false, "v#{i % 2}" ] ][i % 4]
          token = slots.acquire(tier, low: low, visitor: visitor)
          next unless token
          lock.synchronize { slots.counts.each { |k, v| max[k] = [ max[k], v ].max } }
          slots.release(token)
        end
      end
    end
    threads.each(&:join)
    expect(slots.counts).to eq(nonmember: 0, untrusted: 0, low: 0, visitors: 0)
    expect(max[:nonmember]).to be <= settings.nonmember_cap
    expect(max[:untrusted]).to be <= settings.untrusted_cap
    expect(max[:low]).to be <= settings.low_cap
  end

  it "lets one visitor use a quiet pool" do
    3.times { expect(slots.acquire(:regular, low: false, visitor: "v")).to be_present }
  end

  it "caps a visitor when the pool is nearly full" do
    2.times { slots.acquire(:regular, low: false, visitor: "v") }
    slots.acquire(:regular, low: false)
    expect(slots.acquire_with_reason(:regular, low: false, visitor: "v")).to eq([ nil, "visitor_cap" ])
    expect(slots.acquire(:regular, low: false, visitor: "w")).to be_present
  end

  it "frees a visitor slot on release" do
    tokens = 2.times.map { slots.acquire(:regular, low: false, visitor: "v") }
    slots.release(tokens.pop)
    expect(slots.counts[:visitors]).to eq(1)
    slots.release(tokens.pop)
    expect(slots.counts).to eq(nonmember: 0, untrusted: 0, low: 0, visitors: 0)
  end
end
