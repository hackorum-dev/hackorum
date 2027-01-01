require "rails_helper"

RSpec.describe MailRebuild do
  before do
    described_class.find_or_create_by!(id: 1).update!(completed_at: nil)
    allow(described_class).to receive(:general!)
  end

  it "requires a positive result and reconciles work left by an older worker" do
    expect(described_class.complete?).to be(false)
    msg = create(:message, sent_at: Time.current)
    expect { described_class.run! }.to raise_error(ArgumentError)
    expect(MailRepair.sole.message_id).to eq(msg.id)
    MailRepair.sole.update!(outcome: "unchanged")
    described_class.run!
    expect(described_class.complete?).to be(true)
  end

  %i[general lists features cache].each do |step|
    it "does not certify a failed #{step} rebuild" do
      case step
      when :general then allow(described_class).to receive(:general!).and_raise("failed")
      when :lists then allow(Stats::Lists::Builder).to receive(:new).and_raise("failed")
      when :features then allow(FeatureStats::Facts).to receive(:rebuild!).and_raise("failed")
      when :cache
        allow(Stats::Cache).to receive(:invalidate!).and_call_original
        allow(FeatureStats::Facts).to receive(:rebuild!) { allow(Stats::Cache).to receive(:invalidate!).and_raise("failed") }
      end
      expect { described_class.run! }.to raise_error("failed")
      expect(described_class.complete?).to be(false)
    end
  end
end
