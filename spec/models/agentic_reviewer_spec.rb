require "rails_helper"

RSpec.describe AgenticReviewer do
  describe "name" do
    it "is unique case-insensitively, including disabled reviewers" do
      create(:agentic_reviewer, name: "Robo", disabled_at: Time.current)
      dup = build(:agentic_reviewer, name: "rOBO")
      expect(dup).not_to be_valid
      expect(dup.errors[:name]).to be_present
    end
  end

  describe "homepage_url" do
    it "allows blank and http(s) urls" do
      expect(build(:agentic_reviewer, homepage_url: nil)).to be_valid
      expect(build(:agentic_reviewer, homepage_url: "")).to be_valid
      expect(build(:agentic_reviewer, homepage_url: "https://example.org/bot")).to be_valid
    end

    it "rejects other schemes, hostless and overlong urls" do
      [ "javascript:alert(1)", "ftp://example.org", "https://", "not a url", "https://example.org/#{'a' * 2000}" ].each do |url|
        expect(build(:agentic_reviewer, homepage_url: url)).not_to be_valid, url
      end
    end
  end

  describe "category_colors validation" do
    it "rejects green" do
      expect(build(:agentic_reviewer, category_colors: { "bug" => "green" })).not_to be_valid
    end

    it "rejects bad keys" do
      expect(build(:agentic_reviewer, category_colors: { "bad key" => "red" })).not_to be_valid
      expect(build(:agentic_reviewer, category_colors: { ("a" * 41) => "red" })).not_to be_valid
    end
  end

  describe "#update_category_colors" do
    let(:reviewer) { create(:agentic_reviewer) }
    let!(:review) do
      create(:agentic_review, agentic_reviewer: reviewer, color: "red",
             counts: [ { "category" => "bug", "count" => 1, "color" => "red" } ])
    end
    let!(:finding) do
      create(:agentic_review_finding, agentic_review: review, category: "bug", color: "red")
    end

    it "recolors stored counts, findings and review color" do
      expect(reviewer.update_category_colors("bug" => "orange", "nit" => "gray")).to be(true)

      review.reload
      expect(review.counts.first["color"]).to eq("orange")
      expect(review.findings.first.color).to eq("orange")
      expect(review.color).to eq("orange")
      expect(reviewer.reload.category_colors["bug"]).to eq("orange")
    end

    it "refuses dropping a category in use" do
      before = reviewer.category_colors.dup
      expect(reviewer.update_category_colors("nit" => "gray")).to be(false)
      expect(reviewer.errors.full_messages.join).to include("bug is used by stored reviews")
      expect(reviewer.reload.category_colors).to eq(before)
    end
  end

  describe "disable!/enable!" do
    let(:reviewer) { create(:agentic_reviewer) }
    let(:owner) { reviewer.user }
    let(:admin) { create(:user, admin: true) }

    it "stops the owner from re-enabling after admin disable" do
      reviewer.disable!(by: admin)
      expect { reviewer.enable!(by: owner) }.to raise_error(AgenticReviewer::NotAllowed)
      reviewer.enable!(by: admin)
      expect(reviewer.reload.disabled_at).to be_nil
    end

    it "stops the owner from re-disabling an admin disable" do
      reviewer.disable!(by: admin)
      expect { reviewer.disable!(by: owner) }.to raise_error(AgenticReviewer::NotAllowed)
      expect(reviewer.reload.disabled_by).to eq(admin)
    end

    it "lets the owner re-enable their own disable" do
      reviewer.disable!(by: owner)
      reviewer.enable!(by: owner)
      expect(reviewer.reload.disabled_at).to be_nil
    end
  end
end
