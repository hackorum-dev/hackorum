require "rails_helper"

RSpec.describe "Topic agentic reviews modal", type: :request do
  let(:reviewer) { create(:agentic_reviewer, name: "Sentinel") }
  let(:topic) { create(:topic) }
  let!(:messages) do
    Array.new(3) { |i| create(:message, topic: topic, is_patch_submission: true, created_at: (3 - i).days.ago) }
  end

  def review(message, findings: [], reviewer: self.reviewer, **attrs)
    r = create(:agentic_review, message: message, agentic_reviewer: reviewer, verdict: "Needs work", color: "red", **attrs)
    findings.each_with_index do |(fid, status), i|
      create(:agentic_review_finding, agentic_review: r, fid: fid, status: status, position: i, url: "https://example.com/f/#{fid}/#{r.id}")
    end
    r
  end

  def page
    Nokogiri::HTML(response.body)
  end

  before do
    review(messages[0], findings: [ [ "F1", "open" ], [ "F2", "open" ] ])
    review(messages[1], findings: [ [ "F1", "open" ], [ "F2", "open" ] ])
    review(messages[2], findings: [ [ "F1", "fixed" ], [ "F2", "open" ] ])
  end

  it "renders axis, verdict strip and finding rows" do
    get agentic_reviews_topic_path(topic)

    expect(response).to have_http_status(:ok)
    expect(page.at_css("turbo-frame#topic-agentic-modal")).to be_present
    expect(page.at_css(".agentic-tl-title").text).to include("Sentinel", "run by", "3 of 3 patchsets reviewed")
    expect(page.css(".agentic-srow-head .agentic-sq-head").map(&:text)).to eq(%w[1 2 3])
    expect(page.css(".agentic-srow-verdict a.agentic-sq-red").size).to eq(3)
    expect(page.at_css(".agentic-srow-verdict a.agentic-sq-red")[:title]).to eq("v1: Needs work")

    open_rows = page.css(".agentic-open .agentic-srow")
    expect(open_rows.size).to eq(1)
    expect(open_rows.first.text).to include("F2", "open since v1")

    closed = page.at_css("details.agentic-closed")
    expect(closed.at_css("summary").text).to include("Fixed / withdrawn", "1")
    expect(closed.text).to include("F1", "fixed v3")
    expect(page.css(".agentic-tl .agentic-sq-fixed").size).to eq(1)
  end

  it "says when reviewer sends no finding ids" do
    other = create(:agentic_reviewer, name: "Plain")
    create(:agentic_review, message: messages[2], agentic_reviewer: other, verdict: "ok", color: "green")

    get agentic_reviews_topic_path(topic)

    expect(page.text).to include("sends no finding IDs")
  end

  it "hides admin controls from anonymous viewers" do
    get agentic_reviews_topic_path(topic)

    expect(page.css("form button, form input[type=submit]")).to be_empty
  end

  context "as admin" do
    let(:admin) { create(:user, admin: true) }

    before { sign_in_as(admin) }

    it "shows hide and disable controls" do
      get agentic_reviews_topic_path(topic)

      forms = page.css("form").map { |f| f[:action] }
      expect(forms.grep(%r{/agentic_reviews/\d+/hide}).size).to eq(3)
      expect(forms).to include("/agentic_reviewers/#{reviewer.id}/disable")
    end

    it "lists hidden reviews with unhide" do
      hidden = AgenticReview.where(message: messages[1]).first
      hidden.update!(hidden_at: Time.current, hidden_by: admin)

      get agentic_reviews_topic_path(topic)

      forms = page.css("form").map { |f| f[:action] }
      expect(forms).to include("/agentic_reviews/#{hidden.id}/unhide")
      expect(page.at_css(".agentic-hidden-list").text).to include("Sentinel", "v2")
    end
  end
end
