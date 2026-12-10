require "rails_helper"

RSpec.describe "Topic list agentic review icon", type: :request do
  let(:reviewer) { create(:agentic_reviewer, name: "Sentinel") }

  def row(category, count, color)
    { "category" => category, "count" => count, "color" => color }
  end

  def topic_with_patches(count, title: "Agentic topic")
    topic = create(:topic, title: title)
    messages = Array.new(count) do |i|
      create(:message, topic: topic, is_patch_submission: true, created_at: (count - i).days.ago)
    end
    [ topic, messages ]
  end

  def review(message, counts, **attrs)
    r = build(:agentic_review, message: message, agentic_reviewer: reviewer, counts: counts, **attrs)
    r.color = r.compute_color
    r.save!
  end

  it "shows a red icon with badge and latest status" do
    topic, (_v1, v2) = topic_with_patches(2)
    review(v2, [ row("bug", 3, "red"), row("likely_bug", 2, "orange") ], verdict: "Needs work")

    get root_path

    html = Nokogiri::HTML(response.body)
    icon = html.at_css(".agentic-icon.agentic-red")
    expect(icon).to be_present
    expect(icon.at_css(".agentic-badge").text).to eq("3")
    expect(icon.text).to include("v2 · latest")
    expect(icon.text).to include("Sentinel")
    expect(icon.text).to include("Needs work")
    expect(icon.text).to include("1 agentic review of the latest patchset (v2,")
    expect(icon.at_css("a[href='#{topic_path(topic)}']").text).to eq("Agentic reviews")
    expect(icon[:class]).not_to include("agentic-stale")
  end

  it "marks a review of an older patchset as stale" do
    _topic, (v1, _v2) = topic_with_patches(2)
    review(v1, [ row("bug", 1, "red") ])

    get root_path

    icon = Nokogiri::HTML(response.body).at_css(".agentic-icon")
    expect(icon[:class]).to include("agentic-stale")
    expect(icon.at_css("i.fa-clock-rotate-left.agentic-clock")).to be_present
    expect(icon.text).to include("v1 · not latest")
    expect(icon.text).to include("Reviewed v1. Latest patchset v2 has no agentic review yet.")
  end

  it "shows no badge for a green review" do
    _topic, (v1,) = topic_with_patches(1)
    review(v1, [])

    get root_path

    icon = Nokogiri::HTML(response.body).at_css(".agentic-icon.agentic-green")
    expect(icon).to be_present
    expect(icon.at_css(".agentic-badge")).to be_nil
  end

  it "shows no icon for a topic without reviews" do
    topic_with_patches(1)

    get root_path

    expect(response.body).not_to include("agentic-icon")
  end

  it "renders the icon on the search page" do
    _topic, (v1,) = topic_with_patches(1, title: "Zebrafish search")
    review(v1, [ row("bug", 1, "red") ])

    get search_topics_path, params: { q: "Zebrafish" }

    expect(response.body).to include("agentic-icon")
  end

  it "renders the icon in row_states" do
    topic, (v1,) = topic_with_patches(1)
    review(v1, [ row("bug", 1, "red") ])
    sign_in_as(create(:user))

    get row_states_topics_path, params: { topic_ids: [ topic.id ] }, as: :turbo_stream

    expect(response.body).to include("agentic-icon")
  end
end
