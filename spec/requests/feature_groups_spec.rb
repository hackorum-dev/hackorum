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
    bot = Classify.bot_user
    NoteBuilder.new(author: bot).create!(topic: topic, body: "@global #feature #moderate")
    get feature_group_path(group.slug)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Parallel vacuum", "Vacuum with workers", "17", "shipped",
                                     "Parallel vacuum patch", "feature", "moderate")
  end

  it "shows the version line with contributing threads" do
    Classify::Setup.call!
    NoteBuilder.new(author: Classify.bot_user).create!(topic: topic, body: "@global #feature #moderate")
    group.feature_group_versions.find_by(major: 17).update!(
      role: "improved",
      details: { "topic_ids" => [ topic.id ], "size" => "moderate", "changes" => 6, "lines_added" => 2300, "lines_removed" => 400 }
    )
    get feature_group_path(group.slug)
    expect(response.body).to include("PostgreSQL 17 · shipped · improved · moderate · 6 commits · +2.3k / -400 lines")
    expect(response.body).to include("feature-group-version-threads")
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

  it "lists only live groups with member threads" do
    create(:feature_group, name: "Memberless", source: "llm")
    merged = create(:feature_group, name: "Merged group")
    create(:feature_group_topic, feature_group: merged, topic: create(:topic))
    merged.merge_into!(group)
    get feature_groups_path
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Parallel vacuum")
    expect(response.body).not_to include("Memberless")
    expect(response.body).not_to include("Merged group")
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
    let(:area_topic) { create(:topic, title: "Area direct thread") }
    let(:child_topic) { create(:topic, title: "Child thread") }
    let(:loose) { create(:feature_group, name: "Loose group") }

    before do
      create(:feature_group_topic, feature_group: area, topic: area_topic)
      create(:feature_group_topic, feature_group: child, topic: child_topic)
      create(:feature_group_topic, feature_group: loose, topic: create(:topic))
    end

    it "nests groups under areas with rolled up counts and an Unsorted section" do
      get feature_groups_path
      body = response.body
      expect(body).to include("Unsorted")
      expect(body).to match(/Replication.*?2 threads.*?Slot sync.*?1 thread/m)
      expect(body.index("Unsorted")).to be < body.index("Loose group")
      expect(body.index("Slot sync")).to be < body.index("Unsorted")
    end

    it "shows an area breadcrumb on a child" do
      get feature_group_path(child.slug)
      expect(response.body).to include("feature-group-crumb", feature_group_path(area.slug), "Replication")
    end

    it "lists children and direct threads on an area" do
      get feature_group_path(area.slug)
      expect(response.body).to include("Groups", "Slot sync", "Area direct thread")
      expect(response.body).not_to include("Child thread")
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
    let(:other_area) { create(:feature_group, name: "Free area", area: true) }

    before do
      create(:feature_group_topic, feature_group: area, topic: create(:topic, title: "Area direct thread"))
      create(:feature_group_topic, feature_group: child, topic: create(:topic, title: "Child thread"))
      create(:feature_group_topic, feature_group: other_area, topic: create(:topic))
    end

    it "nests categories over areas over groups" do
      get feature_groups_path
      body = response.body
      expect(body).to match(/Replication and backup.*?2 threads.*?Replication.*?2 threads.*?Slot sync.*?1 thread/m)
      expect(body).to include("Free area", feature_group_path(cat.slug))
      expect(body.index("Slot sync")).to be < body.index("Free area")
    end

    it "lists areas with rolled up counts on a category page and no threads" do
      get feature_group_path(cat.slug)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Areas", feature_group_path(area.slug), "2 threads")
      expect(response.body).not_to include("Area direct thread", "Child thread")
    end

    it "shows the category and area crumbs on a group" do
      get feature_group_path(child.slug)
      expect(response.body).to match(/feature-group-crumb.*#{feature_group_path(cat.slug)}.*#{feature_group_path(area.slug)}/m)
    end
  end
end
