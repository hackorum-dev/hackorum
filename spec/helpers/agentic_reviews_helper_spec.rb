require "rails_helper"

RSpec.describe AgenticReviewsHelper, type: :helper do
  describe "#agentic_chips" do
    it "skips zero counts and keeps order" do
      counts = [
        { "category" => "bug", "count" => 2, "color" => "red" },
        { "category" => "nit", "count" => 0, "color" => "gray" },
        { "category" => "style", "count" => 1, "color" => "gray" }
      ]
      html = Nokogiri::HTML.fragment(helper.agentic_chips(counts))
      expect(html.css(".agentic-chip").map(&:text)).to eq([ "2 bug", "1 style" ])
      expect(html.at_css(".agentic-chip.agentic-red")).to be_present
    end

    it "is empty without counts" do
      expect(helper.agentic_chips([])).to eq("")
      expect(helper.agentic_chips(nil)).to eq("")
    end
  end

  describe "#agentic_pill" do
    it "renders text with the color class" do
      html = Nokogiri::HTML.fragment(helper.agentic_pill("Needs work", "orange"))
      expect(html.at_css(".agentic-pill.agentic-orange").text).to eq("Needs work")
    end

    it "escapes text" do
      expect(helper.agentic_pill("<b>", "red")).to include("&lt;b&gt;")
    end
  end

  describe "standalone pill color" do
    let(:line) do
      AgenticReviews::TopicSummaries::Line.new(
        reviewer_name: "r", owner_name: "o", verdict: "LGTM", verdict_color: "green", color: "red",
        counts: [ { "category" => "bug", "count" => 1, "color" => "red" } ], url: "https://x.example"
      )
    end

    it "uses the overall color alone, the verdict color next to chips" do
      expect(helper.agentic_standalone_color(line)).to eq("red")
      expect(Nokogiri::HTML.fragment(helper.agentic_standalone_pill(line)).at_css(".agentic-pill.agentic-red").text).to eq("LGTM")
      expect(Nokogiri::HTML.fragment(helper.agentic_side_pills(line)).at_css(".agentic-pill.agentic-green")).to be_present
    end
  end
end
