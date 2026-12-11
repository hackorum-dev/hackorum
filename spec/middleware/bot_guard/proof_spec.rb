require "rails_helper"

RSpec.describe BotGuard::Proof do
  let(:id) { "a" * 32 }
  let(:now) { Time.zone.at(1_800_000_000) }

  def solve(challenge, bits, exact: false)
    (0..).each do |n|
      z = described_class.leading_zero_bits(Digest::SHA256.digest("#{challenge}.#{n}"))
      return n.to_s if exact ? z == bits : z >= bits
    end
  end

  it "counts leading zero bits" do
    expect(described_class.leading_zero_bits("\x00\x00\xff".b)).to eq(16)
    expect(described_class.leading_zero_bits("\x00\x1f".b)).to eq(11)
    expect(described_class.leading_zero_bits("\x80".b)).to eq(0)
  end

  it "accepts a solved challenge" do
    c = described_class.challenge(id, now)
    n = solve(c, 8)

    expect(described_class.valid?(visitor_id: id, challenge: c, nonce: n, bits: 8, now: now)).to be(true)
  end

  it "rejects another visitor id" do
    c = described_class.challenge(id, now)
    n = solve(c, 8)

    expect(described_class.valid?(visitor_id: "b" * 32, challenge: c, nonce: n, bits: 8, now: now)).to be(false)
  end

  it "rejects an old challenge" do
    c = described_class.challenge(id, now)
    n = solve(c, 8)

    expect(described_class.valid?(visitor_id: id, challenge: c, nonce: n, bits: 8, now: now + 601)).to be(false)
    expect(described_class.valid?(visitor_id: id, challenge: c, nonce: n, bits: 8, now: now + 600)).to be(true)
  end

  it "rejects a challenge from the future" do
    c = described_class.challenge(id, now + 10)
    n = solve(c, 8)

    expect(described_class.valid?(visitor_id: id, challenge: c, nonce: n, bits: 8, now: now)).to be(false)
  end

  it "rejects junk" do
    c = described_class.challenge(id, now)
    [ [ c, "abc" ], [ c, "1" * 13 ], [ "x", "1" ], [ nil, "1" ], [ c, nil ] ].each do |ch, n|
      expect(described_class.valid?(visitor_id: id, challenge: ch, nonce: n, bits: 8, now: now)).to be(false)
    end
  end

  it "rejects too few bits" do
    c = described_class.challenge(id, now)
    n = solve(c, 8, exact: true)

    expect(described_class.valid?(visitor_id: id, challenge: c, nonce: n, bits: 9, now: now)).to be(false)
  end
end
