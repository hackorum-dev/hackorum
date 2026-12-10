require "rails_helper"

RSpec.describe "Feature groups", type: :request do
  let(:group) { create(:feature_group, name: "Parallel vacuum", summary: "Vacuum with workers") }
  let(:topic) { create(:topic, title: "Parallel vacuum patch", last_message_at: 1.day.ago) }

  before do
    create(:feature_group_topic, feature_group: group, topic: topic)
    create(:feature_group_version, feature_group: group, major: 17, status: "shipped")
  end

  it "shows a group to guests with versions and tagged threads" do
    Classify::Setup.call!
    classify_topic(topic, %w[feature moderate])
    get feature_group_path(group.slug)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Parallel vacuum", "Vacuum with workers", "17", "shipped",
                                     "Parallel vacuum patch", "feature", "moderate")
  end

  it "shows the version line with contributing threads" do
    Classify::Setup.call!
    classify_topic(topic, %w[feature moderate])
    group.feature_group_versions.find_by(major: 17).update!(
      role: "improved",
      details: { "topic_ids" => [ topic.id ], "size" => "moderate", "changes" => 6, "lines_added" => 2300, "lines_removed" => 400 }
    )
    get feature_group_path(group.slug)
    expect(response.body).to include("improvement (LLM) - moderate - 6 commits - +2.3k / -400 lines")
    expect(response.body).to include("fp-version-threads")
  end

  it "hides merged-away topics" do
    gone = create(:topic, title: "Merged away", merged_into_topic_id: topic.id)
    create(:feature_group_topic, feature_group: group, topic: gone)
    get feature_group_path(group.slug)
    expect(response.body).not_to include("Merged away")
  end

  it "redirects a merged slug to the survivor" do
    other = create(:feature_group, name: "Survivor")
    group.merge_into!(other)
    get feature_group_path(group.slug)
    expect(response).to have_http_status(:moved_permanently)
    expect(response).to redirect_to(feature_group_path(other.slug))
  end

  it "404s an unknown slug" do
    get feature_group_path("nope")
    expect(response).to have_http_status(:not_found)
  end

  it "shows a memberless group by slug" do
    empty = create(:feature_group, name: "Empty one", source: "llm")
    get feature_group_path(empty.slug)
    expect(response).to have_http_status(:ok)
  end

  it "works without the bot user" do
    get feature_group_path(group.slug)
    expect(response).to have_http_status(:ok)
  end

  it "links the group from the topic sidebar" do
    get topic_path(topic)
    expect(response.body).to include("Feature:", feature_group_path(group.slug))
  end

  context "with a tree" do
    let(:area) { create(:feature_group, name: "Replication", area: true) }
    let(:child) { create(:feature_group, name: "Slot sync", parent: area) }
    let(:child_topic) { create(:topic, title: "Child thread") }

    before { create(:feature_group_topic, feature_group: child, topic: child_topic) }

    it "shows an area breadcrumb on a child" do
      get feature_group_path(child.slug)
      expect(response.body).to include("feature-group-crumb", feature_group_path(area.slug), "Replication")
    end

    it "area page lists child features" do
      get feature_group_path(area.slug)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Features in this area", "Slot sync", feature_group_path(child.slug))
      expect(response.body).to include("Child thread")
    end

    it "shows the display name in the topic sidebar" do
      get topic_path(child_topic)
      expect(response.body).to include("Replication \u203a Slot sync", feature_group_path(child.slug))
    end
  end

  context "with categories" do
    let(:cat) { create(:feature_group, name: "Replication and backup", category: true) }
    let(:area) { create(:feature_group, name: "Replication", area: true, parent: cat) }
    let(:child) { create(:feature_group, name: "Slot sync", parent: area) }

    it "category redirects to zoomed dashboard" do
      get feature_group_path(cat.slug)
      expect(response).to have_http_status(:found)
      expect(response).to redirect_to(feature_dashboard_path(node: cat.slug))
    end

    it "shows the category and area crumbs on a group" do
      get feature_group_path(child.slug)
      expect(response.body).to match(/feature-group-crumb.*#{feature_group_path(cat.slug)}.*#{feature_group_path(area.slug)}/m)
    end
  end

  context "page sections" do
    before do
      create(:release_tag, name: "REL_19_BETA1", released_at: 2.months.ago)
      Classify::Setup.call!
    end

    it "feature page renders" do
      classify_topic(topic, %w[feature moderate])
      create(:message, topic: topic, created_at: 1.week.ago)
      FeatureStats::Facts.rebuild!(FeatureStats::Cycles.current)
      get feature_group_path(group.slug)
      expect(response).to have_http_status(:ok)
      text = response.body
      %w[Activity\ and\ people Work\ in\ progress Open\ bugs Versions All\ threads History].each do |h|
        expect(text).to include(h)
      end
      expect(text.index("Activity and people")).to be < text.index("Work in progress")
      expect(text.index("Open bugs")).to be < text.index("Versions")
      expect(text.index("Versions")).to be < text.index("id=\"threads\"")
    end

    it "feature with no threads" do
      empty = create(:feature_group, name: "Empty one")
      get feature_group_path(empty.slug)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("No threads yet")
    end

    it "sorts and filters the threads table" do
      classify_topic(topic, %w[bug])
      get feature_group_path(group.slug, tab: "bugs", sort: "title", dir: "asc")
      expect(response.body).to include("Parallel vacuum patch")
      get feature_group_path(group.slug, tab: "features")
      expect(response.body).not_to include("Parallel vacuum patch")
    end

    it "renders no empty role cells" do
      create(:message, topic: topic, created_at: 1.year.ago)
      create(:message, topic: topic, created_at: 1.week.ago)
      get feature_group_path(group.slug)
      expect(response.body).to include("fp-r-discussed")
      expect(response.body).not_to include('class="fp-r-"')
    end

    it "guest sees no agree button" do
      get feature_group_path(group.slug)
      expect(response.body).not_to include("Agree with this feature")
    end

    it "signed in user agrees from the page" do
      sign_in_as(create(:user))
      get feature_group_path(group.slug)
      expect(response.body).to include("Agree with this feature")
      post agree_feature_group_review_path(group.slug), params: { lock_version: group.lock_version }
      expect(response).to redirect_to(feature_group_path(group.slug))
      follow_redirect!
      expect(response.body).to include("agreed")
      expect(response.body).to include("You agreed")
    end

    it "links edit to the classification dialog for signed in users" do
      sign_in_as(create(:user))
      get feature_group_path(group.slug)
      expect(response.body).to include("classification=open")
    end
  end

  context "views and layout" do
    let(:cat) { create(:feature_group, name: "Replication and backup", category: true) }
    let(:area) { create(:feature_group, name: "Replication", area: true, parent: cat) }
    let!(:child) { create(:feature_group, name: "Slot sync", parent: area) }
    let!(:sibling) { create(:feature_group, name: "Sibling feature", parent: area) }

    def doc = Nokogiri::HTML(response.body)

    it "area page has the toggle with the page highlighted and a label" do
      get feature_group_path(area.slug)
      expect(doc.at_css(".fp-kind").text).to eq("Feature page")
      expect(doc.at_css(".fd-toggle span.is-on").text).to eq("Feature page")
      expect(doc.at_css(".fd-toggle a")["href"]).to eq(feature_dashboard_path(node: area.slug))
    end

    it "feature page has no toggle" do
      get feature_group_path(child.slug)
      expect(doc.at_css(".fd-toggle")).to be_nil
      expect(doc.at_css(".fp-kind").text).to eq("Feature page")
    end

    it "puts title, edit and status in one row and chips below" do
      sign_in_as(create(:user))
      get feature_group_path(child.slug)
      bar = doc.at_css(".fp-titlebar")
      expect(bar.at_css("h1").text).to eq("Slot sync")
      expect(bar.at_css(".fp-actions")).to be_present
      expect(bar.at_css(".fp-wiki a[href='#fp-history']")).to be_present
      expect(doc.at_css(".fp-titlebar + .fp-summary, .fp-titlebar + .fp-chips")).to be_present
    end

    it "lists related first, then every other sibling once with activity numbers" do
      create(:feature_group, name: "Quiet one", parent: area)
      mine = create(:topic)
      create(:feature_group_topic, topic: mine, feature_group: child)
      other = create(:topic)
      create(:feature_group_topic, topic: other, feature_group: sibling)
      create(:topic_link, topic: mine, other_topic: other)
      get feature_group_path(child.slug)
      body = doc.text.squish
      expect(body.index("Related features")).to be < body.index("Other features in Replication")
      expect(body).not_to include("same area")
      expect(doc.css("a[href='#{feature_group_path(sibling.slug)}']").size).to eq(1)
      expect(doc.css(".fp-peers li").map { |li| li.at_css("a").text }).to eq([ "Quiet one" ])
      expect(doc.at_css(".fp-peers .fp-act").text).to eq("0")
    end

    it "area page lists its features with activity numbers" do
      get feature_group_path(area.slug)
      items = doc.css(".fp-peers li").map { |li| [ li.at_css("a").text, li.at_css(".fp-act").text ] }
      expect(items).to match_array([ [ "Sibling feature", "0" ], [ "Slot sync", "0" ] ])
    end

    it "names automated history rows and groups them" do
      topics = Array.new(3) { create(:topic) }
      topics.each do |t|
        create(:feature_group_topic, topic: t, feature_group: child)
        create(:wiki_edit, domain: "classification", topic: t, kind: "tree_apply", user: nil, endorses: false,
                           diff: { "feature_group_id" => [ nil, child.id ] })
      end
      get feature_group_path(child.slug)
      text = doc.at_css("#fp-history").text.squish
      expect(text).to include("Area pass,", "placed 3 threads here")
      expect(text).not_to match(/someone/i)
      expect(doc.css("#fp-history details li").size).to eq(3)
    end
  end

  context "work in progress" do
    before do
      create(:release_tag, name: "REL_19_BETA1", released_at: 2.months.ago)
      Classify::Setup.call!
      classify_topic(topic, %w[performance major])
      create(:message, topic: topic, created_at: 1.week.ago)
      FeatureStats::Facts.rebuild!(FeatureStats::Cycles.current)
    end

    it "shows kind and size without new or improvement claims and offers sorts" do
      get feature_group_path(group.slug)
      doc = Nokogiri::HTML(response.body)
      expect(doc.at_css("#wip .fp-pill").text).to eq("performance, major")
      links = doc.css("#wip > p.fd-desc a").map(&:text)
      expect(links).to eq([ "messages", "last message", "size" ])
      expect(doc.at_css("#wip > p.fd-desc b").text).to eq("people")
      get feature_group_path(group.slug, wip: "size")
      expect(Nokogiri::HTML(response.body).at_css("#wip > p.fd-desc b").text).to eq("size")
    end

    it "has a size column in All threads" do
      get feature_group_path(group.slug)
      doc = Nokogiri::HTML(response.body)
      expect(doc.css("#threads th").map(&:text)).to include("Size")
      expect(doc.css("#threads tbody td").map(&:text)).to include("major")
    end
  end
end
