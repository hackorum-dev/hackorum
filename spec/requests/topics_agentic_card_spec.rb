require "rails_helper"

RSpec.describe "Topic page agentic card", type: :request do
  let(:reviewer) { create(:agentic_reviewer, name: "Sentinel") }
  let(:topic) { create(:topic, title: "Card topic") }
  let!(:v1) { create(:message, topic: topic, is_patch_submission: true, created_at: 3.days.ago) }
  let!(:v2) { create(:message, topic: topic, is_patch_submission: true, created_at: 2.days.ago) }
  let(:page) { Nokogiri::HTML(response.body) }

  def row(category, count, color)
    { "category" => category, "count" => count, "color" => color }
  end

  def review(message, counts, reviewer: self.reviewer, findings: [], **attrs)
    r = build(:agentic_review, message: message, agentic_reviewer: reviewer, counts: counts, **attrs)
    r.color = r.compute_color
    r.save!
    findings.each_with_index do |f, i|
      create(:agentic_review_finding, { agentic_review: r, position: i + 1 }.merge(f))
    end
    r
  end

  context "latest patchset reviewed by two reviewers" do
    before do
      other = create(:agentic_reviewer, name: "Autoreviewer")
      review(v1, [ row("bug", 2, "red") ], findings: [
        { fid: "F1", category: "bug", color: "red", text: "old bug" },
        { fid: "F2", category: "bug", color: "red", text: "fixed later" }
      ])
      review(v2, [ row("bug", 1, "red"), row("nit", 1, "gray") ], verdict: "Needs work", findings: [
        { fid: "F1", category: "bug", color: "red", text: "old bug", url: "https://example.com/f1" },
        { fid: "F3", category: "nit", color: "gray", text: "tiny nit" },
        { fid: "F2", category: "bug", color: "red", text: "fixed later", status: "fixed" }
      ])
      review(v2, [ row("issue", 1, "orange") ], reviewer: other, findings: [
        { category: "issue", color: "orange", text: "no id finding" }
      ])
      get topic_path(topic)
    end

    it "renders card with both reviewers and verdict" do
      card = page.at_css("section#agentic-reviews.agentic-card.agentic-red")
      expect(card).to be_present
      expect(card.text).to include("Agentic reviews of the latest patchset", "Sentinel", "Autoreviewer", "Needs work", "2 reviewers")
      expect(card.at_css(".agentic-card-sub a")[:href]).to eq("#message-#{v2.id}")
      expect(card.at_css(".agentic-card-sub").text).to include("v2", "#2")
      expect(card.at_css(".agentic-card-head .agentic-pill").text).to eq("worst: bug")
      expect(card.at_css("a[target=_blank][rel=noopener]").text).to include("Full review")
    end

    it "lists all open findings unfolded with labels" do
      card = page.at_css("#agentic-reviews")
      expect(card.css("details")).to be_empty
      items = card.css(".agentic-findings li")
      expect(items.map { |li| li.at_css(".agentic-ftext").text }).to include("old bug", "tiny nit", "no id finding")
      expect(card.text).not_to include("fixed later")
      old = items.find { |li| li.text.include?("old bug") }
      expect(old.at_css(".agentic-since").text).to eq("since v1")
      expect(old.at_css("a[href='https://example.com/f1']")).to be_present
      nit = items.find { |li| li.text.include?("tiny nit") }
      expect(nit.at_css(".agentic-since.agentic-new").text).to eq("new")
      noid = items.find { |li| li.text.include?("no id finding") }
      expect(noid.at_css(".agentic-since")).to be_nil
    end

    it "shows newly fixed count" do
      expect(page.at_css("#agentic-reviews").text).to include("1 fixed in this version")
    end

    it "renders modal link and disclaimer" do
      card = page.at_css("#agentic-reviews")
      expect(card.at_css("a[href='#{agentic_reviews_topic_path(topic)}']").text).to include("All agentic reviews, history")
      expect(card.at_css("turbo-frame#topic-agentic-modal")).to be_present
      expect(card.text).to include("Agentic reviews are LLM output, read the full review before acting on it.")
    end

    it "renders sidebar block" do
      block = page.css("section.sidebar-block").find { |s| s.at_css(".sidebar-block-label")&.text == "Agentic reviews" }
      expect(block).to be_present
      expect(block.at_css("a[href='#{agentic_reviews_topic_path(topic)}']").text).to include("All")
      lines = block.css(".agentic-sideline")
      expect(lines.size).to eq(2)
      expect(lines.first.text).to include("v2 (latest):", "Needs work", "issue")
      expect(lines.last.text).to include("v1:", "bug")
    end
  end

  it "colors standalone pills by the overall color, not the verdict color" do
    review(v2, [ row("bug", 1, "red") ], verdict: "LGTM", verdict_color: "green")
    get topic_path(topic)
    block = page.css("section.sidebar-block").find { |sec| sec.at_css(".sidebar-block-label")&.text == "Agentic reviews" }
    expect(block.at_css(".agentic-sideline .agentic-pill.agentic-red").text).to eq("LGTM")
    expect(block.at_css(".agentic-pill.agentic-green")).to be_nil

    get patchsets_details_topic_path(topic)
    mini = Nokogiri::HTML(response.body).at_css(".agentic-ps-cell .agentic-mini")
    expect(mini["class"]).to include("agentic-red")
    expect(mini.text).to include("LGTM")
  end

  it "labels a re-reported fid as new when first seen in this version" do
    review(v2, [ row("bug", 1, "red") ], findings: [ { fid: "F9", category: "bug", color: "red", text: "fresh" } ])
    get topic_path(topic)
    expect(page.at_css("#agentic-reviews .agentic-since").text).to eq("new")
  end

  it "shows stale card for an older patchset" do
    review(v1, [ row("bug", 1, "red") ], findings: [ { fid: "F1", category: "bug", color: "red", text: "b" } ])
    get topic_path(topic)
    card = page.at_css("#agentic-reviews")
    expect(card[:class]).to include("agentic-gray")
    expect(card.text).to include("Agentic reviews of an older patchset (v1)", "Latest patchset v2 has no agentic review yet")
  end

  it "shows at most 3 sidebar lines" do
    4.times do |i|
      m = create(:message, topic: topic, is_patch_submission: true, created_at: i.hours.ago)
      review(m, [ row("bug", 1, "red") ])
    end
    get topic_path(topic)
    block = page.css("section.sidebar-block").find { |s| s.at_css(".sidebar-block-label")&.text == "Agentic reviews" }
    expect(block.css(".agentic-sideline").size).to eq(3)
  end

  it "uses verdict as worst label when only verdict is red" do
    review(v2, [], verdict: "Rejected", verdict_color: "red")
    get topic_path(topic)
    expect(page.at_css("#agentic-reviews .agentic-card-head .agentic-pill").text).to eq("worst: Rejected")
  end

  it "renders nothing without reviews" do
    get topic_path(topic)
    expect(page.at_css("#agentic-reviews")).to be_nil
    expect(page.css(".sidebar-block-label").map(&:text)).not_to include("Agentic reviews")
  end

  it "does not show hidden reviews" do
    r = review(v2, [ row("bug", 1, "red") ])
    r.update!(hidden_at: Time.current)
    get topic_path(topic)
    expect(page.at_css("#agentic-reviews")).to be_nil
  end
end
