require "rails_helper"

RSpec.describe AgenticReviews::Colors do
  it "picks the worst color, ignoring nil" do
    expect(described_class.worst(%w[gray red orange])).to eq("red")
    expect(described_class.worst([ nil, "gray" ])).to eq("gray")
    expect(described_class.worst([])).to be_nil
  end
end
