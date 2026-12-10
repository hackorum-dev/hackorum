require "rails_helper"

RSpec.describe ClassificationState do
  it "requires size for feature" do
    state = build(:classification_state, kind: "feature", enhancement: false)
    expect(state).not_to be_valid
    expect(state.errors[:size]).to be_present
  end

  it "allows not_a_bug only for bug" do
    expect(build(:classification_state, kind: "docs", not_a_bug: true)).not_to be_valid
    expect(build(:classification_state, kind: "bug", not_a_bug: true)).to be_valid
  end

  it "lists tags for a sized enhancement" do
    state = build(:classification_state, kind: "feature", size: "moderate", enhancement: true)
    expect(state.tags).to eq(%w[feature moderate enhancement])
  end
end
