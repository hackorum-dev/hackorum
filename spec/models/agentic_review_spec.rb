require "rails_helper"

RSpec.describe AgenticReview do
  def row(category, count, color)
    { "category" => category, "count" => count, "color" => color }
  end

  describe "#compute_color" do
    it "uses a red verdict over gray counts" do
      review = build(:agentic_review, verdict_color: "red", counts: [ row("nit", 3, "gray") ])
      expect(review.compute_color).to eq("red")
    end

    it "ignores zero counts" do
      review = build(:agentic_review, counts: [ row("bug", 0, "red"), row("likely_bug", 2, "orange") ])
      expect(review.compute_color).to eq("orange")
    end

    it "is green without verdict or counts" do
      expect(build(:agentic_review, counts: []).compute_color).to eq("green")
    end

    it "lets a red count beat a green verdict" do
      review = build(:agentic_review, verdict_color: "green", counts: [ row("bug", 1, "red") ])
      expect(review.compute_color).to eq("red")
    end
  end

  describe ".visible" do
    let!(:review) { create(:agentic_review) }

    it "includes normal reviews" do
      expect(described_class.visible).to include(review)
    end

    it "excludes hidden reviews" do
      review.update!(hidden_at: Time.current)
      expect(described_class.visible).not_to include(review)
    end

    it "excludes reviews of disabled reviewers" do
      review.agentic_reviewer.update!(disabled_at: Time.current)
      expect(described_class.visible).not_to include(review)
    end

    it "excludes reviews of reviewers with deleted owners" do
      review.agentic_reviewer.user.update!(deleted_at: Time.current)
      expect(described_class.visible).not_to include(review)
    end
  end
end
