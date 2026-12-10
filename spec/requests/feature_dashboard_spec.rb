require "rails_helper"

RSpec.describe "Feature dashboard", type: :request do
  let(:from) { Time.utc(2026, 6, 1) }
  let!(:beta18) { create(:release_tag, name: "REL_18_BETA1", released_at: Time.utc(2025, 5, 1)) }
  let!(:beta19) { create(:release_tag, name: "REL_19_BETA1", released_at: from) }
  let!(:cat) { create(:feature_group, name: "Replication and backup", category: true) }
  let!(:area) { create(:feature_group, name: "Logical replication", area: true, parent: cat) }
  let!(:group) { create(:feature_group, name: "Slot sync", parent: area) }

  def page
    Nokogiri::HTML(response.body)
  end

  def thread(title, group, cycle: "pg20", **facts)
    topic = create(:topic, title: title)
    create(:classification_state, topic: topic, kind: "feature", size: "minor", enhancement: false)
    create(:feature_group_topic, topic: topic, feature_group: group) if group
    FeatureThreadCycle.create!({ topic: topic, cycle: cycle, messages: 5, refreshed_at: Time.current,
                                 last_message_at: Time.utc(2026, 7, 1) }.merge(facts))
    topic
  end

  it "renders top level with category boxes" do
    thread("Slot sync failover", group, started_in_cycle: true)
    get feature_dashboard_path
    expect(response).to have_http_status(:ok)
    text = page.text.squish
    expect(text).to include("Features", "Replication and backup", "Active feature threads", "Open bugs",
                            "Committer involved", "No committer reply yet", "Started this cycle",
                            "Committed this cycle", "All active", "Recent changes")
    expect(text).not_to include("Sort a random thread")
    expect(page.css(".fd-box a[href*='node=#{cat.slug}']")).not_to be_empty
    expect(page.at_css("[data-release-chart-kind-value='stack']")).to be_present
  end

  it "shows the agentic review icon on reviewed rows only" do
    reviewed = thread("Reviewed thing", group)
    thread("Plain thing", group)
    msg = create(:message, topic: reviewed, is_patch_submission: true)
    create(:agentic_review, message: msg)
    get feature_dashboard_path
    rows = page.css(".fd-threads tbody tr")
    with = rows.find { |r| r.text.include?("Reviewed thing") }
    without = rows.find { |r| r.text.include?("Plain thing") }
    expect(with.at_css("td:first-child .agentic-icon")).to be_present
    expect(without.at_css(".agentic-icon")).to be_nil
  end

  it "shows box messages and feature share over all kinds" do
    thread("Slot sync failover", group, messages: 5)
    other = create(:topic)
    create(:classification_state, topic: other, kind: "docs")
    create(:feature_group_topic, topic: other, feature_group: group)
    FeatureThreadCycle.create!(topic: other, cycle: "pg20", messages: 15, refreshed_at: Time.current)
    get feature_dashboard_path
    box = page.css(".fd-box").find { |b| b.text.include?("Replication and backup") }
    expect(box.css(".fd-msgs span").map(&:text)).to eq([ "20 messages", "feature work 25%" ])
  end

  it "zooms into a node" do
    thread("Slot sync failover", group)
    get feature_dashboard_path(node: cat.slug)
    expect(response).to have_http_status(:ok)
    expect(page.at_css(".fd-zoom").text).to include("All categories", "Replication and backup")
    expect(page.css(".fd-box").map(&:text).join).to include("Logical replication")
    get feature_dashboard_path(node: cat.slug, tab: "all")
    expect(page.css("table.fd-threads").text).to include("Slot sync failover")
  end

  it "unknown node is 404" do
    get feature_dashboard_path(node: "nope")
    expect(response).to have_http_status(:not_found)
  end

  it "renders with empty facts" do
    get feature_dashboard_path(node: area.slug)
    expect(response).to have_http_status(:ok)
    get feature_dashboard_path(tab: "changes")
    expect(response).to have_http_status(:ok)
  end

  it "cycle selector keeps zoom" do
    get feature_dashboard_path(node: cat.slug, cycle: "pg19")
    expect(response).to have_http_status(:ok)
    form = page.at_css("form.fd-cycle")
    expect(form.at_css("input[name=node]")["value"]).to eq(cat.slug)
    expect(form.css("option").map(&:text).join).to include("PG20", "PG19", "Last 90 days")
    expect(form.at_css("option[selected]").text).to include("PG19")
  end

  it "unknown cycle falls back to the current one" do
    get feature_dashboard_path(cycle: "bogus")
    expect(response).to have_http_status(:ok)
    expect(page.at_css("form.fd-cycle option[selected]").text).to include("PG20")
  end

  it "features index redirects to the dashboard" do
    get "/features"
    expect(response).to have_http_status(:moved_permanently)
    expect(response).to redirect_to("/dashboard/features")
  end

  it "bug numbers link to the bug dashboard filtered by node and cycle" do
    thread("Slot sync failover", group)
    bug_topic = create(:topic)
    run = create(:triage_run, topic: bug_topic, verdict: "confirmed_bug")
    create(:bug_state, topic: bug_topic, triage_run: run, impact: "high")
    create(:bug_thread, topic: bug_topic, reported_at: from + 1.day)
    create(:feature_group_topic, topic: bug_topic, feature_group: group)
    get feature_dashboard_path
    link = page.css("a").find { |a| a["href"].to_s.include?("group=#{cat.slug}") }
    expect(link).to be_present
    expect(link["href"]).to include("group=#{cat.slug}", "reported=pg20")

    get link["href"]
    expect(response).to have_http_status(:ok)
  end

  it "reported filter limits bugs to the cycle" do
    old = create(:topic)
    create(:bug_state, topic: old, triage_run: create(:triage_run, topic: old))
    create(:bug_thread, topic: old, reported_at: from - 1.day)
    recent = create(:topic)
    create(:bug_state, topic: recent, triage_run: create(:triage_run, topic: recent))
    create(:bug_thread, topic: recent, reported_at: from + 1.day)
    ids = Bugs::Filter.new("reported" => "pg20").apply(BugState.all).pluck(:topic_id)
    expect(ids).to eq([ recent.id ])
  end

  it "reported and fixed filters ignore unknown cycle keys" do
    expect(Bugs::Filter.new("fixed" => "nope").to_h).to eq({})
  end

  it "fixed filter limits bugs to threads fixed in the cycle" do
    inside = create(:topic)
    create(:bug_state, topic: inside, triage_run: create(:triage_run, topic: inside))
    create(:bug_thread, topic: inside, reported_at: from - 5.days, fixed_at: from + 1.day)
    outside = create(:topic)
    create(:bug_state, topic: outside, triage_run: create(:triage_run, topic: outside))
    create(:bug_thread, topic: outside, reported_at: from - 50.days, fixed_at: from - 1.day)
    ids = Bugs::Filter.new("fixed" => "pg20").apply(BugState.all).pluck(:topic_id)
    expect(ids).to eq([ inside.id ])
  end

  it "closed bug link matches the closed count" do
    thread("Slot sync failover", group)
    t = create(:topic)
    create(:bug_state, topic: t, triage_run: create(:triage_run, topic: t))
    create(:bug_thread, topic: t, reported_at: from - 5.days, fixed_at: from + 1.day)
    create(:feature_group_topic, topic: t, feature_group: group)
    old = create(:topic)
    create(:bug_state, topic: old, triage_run: create(:triage_run, topic: old))
    create(:bug_thread, topic: old, reported_at: from - 50.days, fixed_at: from - 1.day)
    create(:feature_group_topic, topic: old, feature_group: group)
    get feature_dashboard_path
    link = page.css(".fd-box a").find { |a| a["href"].to_s.include?("fixed=pg20") }
    expect(link["href"]).to include("group=#{cat.slug}")
    expect(link.text).to start_with("1")
    get link["href"]
    expect(Bugs::Filter.new(group: cat.slug, fixed: "pg20").apply(BugState.all).pluck(:topic_id)).to eq([ t.id ])
  end

  describe "navigation" do
    it "area boxes zoom, feature boxes open the feature page, areas get a page link" do
      thread("Slot sync failover", group)
      get feature_dashboard_path(node: cat.slug)
      box = page.css(".fd-box").find { |b| b.at_css("h3").text.include?("Logical replication") }
      hrefs = box.css("h3 a").map { |a| [ a.text, a["href"] ] }
      expect(hrefs.first[1]).to include("node=#{area.slug}")
      expect(hrefs).to include([ "page", feature_group_path(area.slug) ])
      expect(box.css(".fd-sublist a").map { |a| a["href"] }).to include(feature_group_path(group.slug))
    end

    it "sends the zoom target box of a leaf to its feature page" do
      thread("Slot sync failover", group)
      get feature_dashboard_path(node: group.slug)
      link = page.at_css(".fd-box.is-direct h3 a")
      expect(link["href"]).to eq(feature_group_path(group.slug))
    end

    it "titles the dashboard and toggles views on an area only" do
      thread("Slot sync failover", group)
      get feature_dashboard_path(node: area.slug)
      expect(page.at_css("h1").text).to eq("Features dashboard: Logical replication")
      expect(page.at_css("title").text).to include("Features dashboard: Logical replication")
      expect(page.at_css(".fd-toggle span.is-on").text).to eq("Overview")
      expect(page.at_css(".fd-toggle a")["href"]).to eq(feature_group_path(area.slug))
      get feature_dashboard_path(node: cat.slug)
      expect(page.at_css(".fd-toggle")).to be_nil
      get feature_dashboard_path
      expect(page.at_css("h1").text).to eq("Features dashboard")
      get feature_dashboard_path(node: group.slug)
      expect(page.at_css(".fd-toggle")).to be_nil
    end

    it "renders the bug line with spaces" do
      thread("Slot sync failover", group)
      get feature_dashboard_path
      line = page.at_css(".fd-box .fd-bugline:not(.fd-sizeline)").text
      expect(line).to match(/\ABugs: \d+ open \(\d+ high, \d+ medium\), \d+ closed this cycle\z/)
    end
  end

  describe "recent changes" do
    it "names and groups automated rows" do
      topics = Array.new(3) { |i| thread("Auto #{i}", group) }
      topics.each do |t|
        create(:wiki_edit, domain: "classification", topic: t, kind: "tree_apply", user: nil, endorses: false,
                           diff: { "feature_group_id" => [ nil, group.id ] })
      end
      get feature_dashboard_path(node: area.slug, tab: "changes")
      text = page.text.squish
      expect(text).to include("Area pass,", "placed 3 threads here")
      expect(text).not_to match(/someone/i)
      expect(page.css("details.fp-batch li").size).to eq(3)
    end
  end

  describe "sizes and tabs" do
    def sized(title, size, group)
      t = thread(title, group)
      ClassificationState.find_by(topic_id: t.id).update!(size: size)
      t
    end

    it "shows feature size counts linked to the filtered table" do
      sized("Big one", "major", group)
      sized("Small one", "minor", group)
      sized("Small two", "minor", group)
      get feature_dashboard_path(node: area.slug)
      line = page.css(".fd-sizeline").first
      expect(line.text).to eq("Feature threads: 1 major, 2 minor")
      href = line.css("a").last["href"]
      expect(href).to include("size=minor", "tab=all", "node=#{group.slug}")
      get href
      titles = page.css("table.fd-threads td:first-child a").map(&:text)
      expect(titles).to match_array([ "Small one", "Small two" ])
      expect(page.css("table.fd-threads th").map(&:text)).to include("Size")
      expect(page.css("table.fd-threads tbody tr").first.css("td")[2].text).to eq("minor")
      expect(page.at_css(".bug-tabs a.is-on .fd-count").text).to eq("2")
    end

    it "ignores unknown sizes" do
      thread("Slot sync failover", group)
      get feature_dashboard_path(size: "huge")
      expect(response).to have_http_status(:ok)
      expect(page.text).to include("Slot sync failover")
    end

    it "puts All active first and makes it the default" do
      thread("Slot sync failover", group)
      get feature_dashboard_path
      tabs = page.css(".bug-tabs a")
      expect(tabs.first.text).to include("All active")
      expect(tabs.first["class"]).to include("is-on")
      expect(page.css("table.fd-threads td a").map(&:text)).to include("Slot sync failover")
    end

    it "titles the feature share" do
      thread("Slot sync failover", group)
      get feature_dashboard_path
      expect(page.at_css(".fd-msgs span[title]")["title"]).to eq("share of messages in feature and performance threads")
    end

    it "leaves chart room for long legends" do
      thread("Slot sync failover", group)
      get feature_dashboard_path
      expect(page.at_css("[data-release-chart-kind-value='stack']")["style"]).to include("height: 240px")
    end
  end

  it "does not link the direct box size line to the subtree table" do
    t = thread("Direct one", area)
    ClassificationState.find_by(topic_id: t.id).update!(size: "major")
    thread("Child one", group)
    get feature_dashboard_path(node: area.slug)
    direct = page.at_css(".fd-box.is-direct .fd-sizeline")
    expect(direct.text).to eq("Feature threads: 1 major")
    expect(direct.css("a")).to be_empty
    other = page.css(".fd-box:not(.is-direct) .fd-sizeline a").first
    expect(other["href"]).to include("node=#{group.slug}")
  end

  describe "bubbles" do
    def bubbles_data
      JSON.parse(page.at_css("[data-controller='feature-bubbles']")["data-feature-bubbles-data-value"])
    end

    it "dashboard has a bubbles button keeping cycle and node" do
      thread("Slot sync failover", group)
      get feature_dashboard_path(node: cat.slug)
      link = page.at_css("a[href*='/dashboard/features/bubbles']")
      expect(link.text).to include("Bubbles")
      expect(link["href"]).to include("node=#{cat.slug}", "cycle=")
    end

    it "renders the tree in the modal frame" do
      t = thread("<b>Slot</b> sync", group)
      get feature_dashboard_bubbles_path(node: area.slug)
      expect(response).to have_http_status(:ok)
      expect(page.at_css("turbo-frame#feature-bubbles-modal")).to be_present
      data = bubbles_data
      expect(data["metrics"].map { |m| m["key"] }).to eq(%w[messages threads people committers commits started])
      node = data["nodes"].sole
      expect(node).to include("name" => "Slot sync", "kind" => "group", "url" => feature_group_path(group.slug))
      expect(node["children"].sole).to include("name" => "<b>Slot</b> sync", "url" => topic_path(t))
    end

    it "says so when there is nothing" do
      get feature_dashboard_bubbles_path
      expect(page.text).to include("Nothing to show for this cycle.")
      expect(page.at_css("[data-controller='feature-bubbles']")).to be_nil
    end

    it "unknown node is 404" do
      get feature_dashboard_bubbles_path(node: "nope")
      expect(response).to have_http_status(:not_found)
    end
  end
end
