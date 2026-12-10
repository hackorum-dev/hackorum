require "rails_helper"

RSpec.describe AgenticReviews::Colors do
  describe ".worst" do
    it "picks the worst color" do
      expect(described_class.worst(%w[gray red orange])).to eq("red")
    end

    it "ignores nil" do
      expect(described_class.worst([ nil, "gray" ])).to eq("gray")
    end

    it "returns nil for empty" do
      expect(described_class.worst([])).to be_nil
    end
  end
end
