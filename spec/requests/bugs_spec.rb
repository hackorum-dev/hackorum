require "rails_helper"

RSpec.describe "Bugs dashboard", type: :request do
  let(:admin) { create(:user, admin: true) }
  let(:alice) { create(:user, username: "alice") }

  def bug(title, **attrs)
    topic = create(:topic, title: title)
    run = create(:triage_run, topic: topic, verdict: attrs.fetch(:verdict, "confirmed_bug"))
    create(:bug_state, { topic: topic, triage_run: run }.merge(attrs))
  end

  def page
    Nokogiri::HTML(response.body)
  end

  def thread_titles
    page.css(".bug-list tbody td:first-child a").map(&:text)
  end

  def chart_data(kind)
    JSON.parse(page.at_css(%([data-release-chart-kind-value="#{kind}"]))["data-release-chart-data-value"])
  end

  it "drops a thread a human moved to a non-bug kind but keeps a human not_a_bug" do
    gone = bug("Now docs")
    kept = bug("Not a bug")
    create(:classification_state, topic: gone.topic, kind: "docs", human: true)
    create(:classification_state, topic: kept.topic, kind: "bug", not_a_bug: true, human: true)
    get "/dashboard/bugs"
    expect(thread_titles).to eq([ "Not a bug" ])
  end

  it "shows the agentic review icon on reviewed rows only" do
    reviewed = bug("Reviewed crash")
    bug("Plain crash")
    msg = create(:message, topic: reviewed.topic, is_patch_submission: true)
    create(:agentic_review, message: msg)
    get "/dashboard/bugs"
    rows = page.css(".bug-list tbody tr")
    with = rows.find { |r| r.text.include?("Reviewed crash") }
    without = rows.find { |r| r.text.include?("Plain crash") }
    expect(with.at_css("td:first-child .agentic-icon")).to be_present
    expect(without.at_css(".agentic-icon")).to be_nil
  end

  it "renders the dashboard anonymously" do
    bug("Crash in hash join")
    get "/dashboard/bugs"
    expect(response).to have_http_status(:ok)
    text = page.text.squish
    expect(text).to include(
      "Every bug thread here was triaged by an LLM: it tried to reproduce the bug, judged its impact, " \
      "found the affected branches and grouped it with related reports. None of this is final. Anyone signed in " \
      "can check a triage, agree with it, or correct it - every change is public, like a wiki. Numbers below use " \
      "the corrected values where people changed them.",
      "Check the triage of a random unchecked bug", "Crash in hash join"
    )
    expect(page.at_css(".layout-sidebar .bug-filter-form button[type=submit]").text).to eq("Apply")
    expect(page.at_css(".bug-tabs a.is-on").text).to start_with("Threads")
    expect(page.at_css("[data-release-chart-kind-value]")).to be_nil

    get "/dashboard/bugs", params: { tab: "statistics" }
    text = page.text.squish
    expect(text).to include(
      "The two charts below show all bug threads since Feb 2023, also those that never needed a triage; " \
      "the filters do not apply to them.",
      "first message to first fix commit, all fixed bug threads since Feb 2023 - the filters do not apply",
      "Fixing", "Categorization", "In commitfest", "under 1 month", "fix before the report"
    )
    expect(page.at_css(%([data-release-chart-kind-value="grouped"]))).to be_present
    expect(page.at_css(%([data-release-chart-kind-value="stack"]))).to be_present
    expect(chart_data("grouped")["series"].map { |s| s["label"] }).to eq(%w[reported closed])
    expect(chart_data("stack")["series"].map { |s| s["label"] }).to eq([ "closed", "most likely closed", "open" ])
    expect(text).not_to include("no impact set")
    body = response.body
    expect(body.index("bug-halves")).to be < body.index('data-release-chart-kind-value="grouped"')
    expect(page.css(%(.layout-sidebar input[name="tab"])).map { |i| i["value"] }).to eq([ "statistics" ])
  end

  it "has the selectors in the sidebar, multi-valued ones as checkboxes" do
    bug("Crash in hash join", affected_versions: %w[16 17])
    get "/dashboard/bugs", params: { verdict: %w[confirmed_bug needs_info], impact: "high", relation: "fix_together" }
    form = page.at_css(".layout-sidebar .bug-filter-form")
    checked = form.css("input[type=checkbox][checked]").map { |i| [ i["name"], i["value"] ] }
    expect(checked).to contain_exactly([ "verdict[]", "confirmed_bug" ], [ "verdict[]", "needs_info" ], [ "impact[]", "high" ])
    names = form.css("input[type=checkbox]").map { |i| i["name"] }.uniq
    expect(names).to eq(%w[review[] verdict[] impact[] effect[] closure[] step[] waiting[] version[]])
    expect(form.css(%(input[name="version[]"])).map { |i| i["value"] }).to eq(%w[16 17])
    expect(form.css("input[type=radio][name=thread]").size).to eq(6)
    expect(form.at_css("select[name=group]")).to be_present
    expect(form.css("input[type=hidden]").map { |i| [ i["name"], i["value"] ] }).to eq([ [ "relation", "fix_together" ] ])
    expect(page.css(".bug-chip").map { |c| c.text.squish }).to eq([ "Relation: fix together x" ])
  end

  it "filters by several values of one selector" do
    bug("Crash in hash join")
    bug("Needs more", verdict: "needs_info", impact: nil, effect: nil)
    bug("Not really a bug", verdict: "likely_not_a_bug", impact: nil, effect: nil)
    get "/dashboard/bugs", params: { verdict: %w[needs_info likely_not_a_bug] }
    expect(thread_titles).to contain_exactly("Needs more", "Not really a bug")
  end

  it "shows open bugs without an impact" do
    bug("Unsorted bug", impact: nil)
    get "/dashboard/bugs", params: { tab: "statistics" }
    expect(page.text.squish).to include("no impact set")
  end

  it "renders with no thread facts" do
    bug("Crash in hash join")
    expect(BugThread.count).to eq(0)
    get "/dashboard/bugs", params: { tab: "statistics" }
    expect(response).to have_http_status(:ok)
    expect(chart_data("grouped")["series"].flat_map { |s| s["values"] }.sum).to eq(0)
    expect(chart_data("stack")["series"].flat_map { |s| s["values"] }.sum).to eq(0)
    expect(page.text.squish).to include("1 open bug has no reply at all", "Threads (1)")
  end

  it "fills the monthly charts and time to fix from thread facts" do
    state = bug("Crash in hash join")
    create(:bug_thread, topic: state.topic, reported_at: 2.days.ago, fixed_at: 1.day.ago)
    create(:bug_thread, topic: create(:topic), reported_at: 20.days.ago, fixed_at: 1.day.ago)
    get "/dashboard/bugs", params: { verdict: "needs_info", tab: "statistics" }
    expect(page.css(".bug-col em").map(&:text).last(6)).to eq(%w[0 1 1 0 0 0])
    grouped = chart_data("grouped")
    expect(grouped["series"].map { |s| s["values"].sum }).to eq([ 2, 2 ])
    expect(grouped["open"].last).to be(true)
  end

  it "links numbers to filters" do
    bug("Crash in hash join", impact: "high")
    get "/dashboard/bugs", params: { tab: "statistics" }
    hrefs = page.css("a").map { |a| a["href"] }
    expect(hrefs).to include(
      "/dashboard/bugs?closure=open&impact=high&step=no_reply&verdict=confirmed_bug",
      "/dashboard/bugs?verdict=confirmed_bug&waiting=1m",
      "/dashboard/bugs?effect=error&verdict=confirmed_bug",
      "/dashboard/bugs?review=unreviewed"
    )
    expect(hrefs.grep(/llm_differs|fix_time/)).to be_empty
  end

  it "shows the re-run disagreement only when there is one" do
    bug("Crash in hash join", human: true, endorsement_count: 1, llm_differs: true)
    get "/dashboard/bugs", params: { tab: "statistics" }
    expect(page.text.squish).to include("LLM re-run disagrees: 1")
  end

  it "splits the checked card into parts that add up" do
    bug("Fresh thread")
    bug("Stale thread", human: true, endorsement_count: 0)
    get "/dashboard/bugs", params: { tab: "statistics" }
    legend = page.css(".bug-legend-item").map { |a| [ a.xpath("text()").text.squish, a.at_css("strong").text, a["href"] ] }
    expect(legend).to include([ "changed since checked", "1", "/dashboard/bugs?review=stale" ], [ "LLM only", "1", "/dashboard/bugs?review=unreviewed" ])
  end

  it "shows chips only for filters the sidebar does not have" do
    bug("Crash in hash join")
    get "/dashboard/bugs", params: { waiting: "1m", review: "stale", verdict: "likely_not_a_bug", relation: "fix_together", not_a_bug: "llm_only" }
    chips = page.css(".bug-chip").map { |c| c.text.squish }
    expect(chips).to contain_exactly("Relation: fix together x", "Not a bug: llm only x")
  end

  it "filters by verdict" do
    bug("Crash in hash join")
    bug("Not really a bug", verdict: "likely_not_a_bug", impact: nil, effect: nil)
    get "/dashboard/bugs", params: { verdict: "likely_not_a_bug" }
    expect(thread_titles).to eq([ "Not really a bug" ])
  end

  it "filters by review state" do
    bug("Agreed thread", human: true, endorsement_count: 1)
    bug("Fresh thread")
    get "/dashboard/bugs", params: { review: "unreviewed" }
    expect(thread_titles).to eq([ "Fresh thread" ])
  end

  it "narrows the threads tab by thread facts" do
    replied = bug("Replied thread")
    create(:bug_thread, topic: replied.topic, has_replies: true)
    bug("Silent thread")
    get "/dashboard/bugs", params: { thread: "no_replies" }
    expect(thread_titles).to eq([ "Silent thread" ])
  end

  it "links thread rows to the triage dialog" do
    state = bug("Crash in hash join")
    get "/dashboard/bugs"
    link = page.css(".bug-list tbody a").find { |a| a.text == "Crash in hash join" }
    expect(link["href"]).to eq("/topics/#{state.topic_id}?triage=open")
  end

  it "shows recent changes in a tab" do
    state = bug("Crash in hash join")
    create(:wiki_edit, topic: state.topic, user: alice)
    get "/dashboard/bugs", params: { tab: "changes" }
    expect(page.text).to include("alice agreed")
    expect(page.css("a").map { |a| a["href"] }).to include("/dashboard/bugs/changes", "/topics/#{state.topic_id}?triage=open")
  end

  it "shows same-bug clusters in a tab" do
    a = bug("First report")
    b = bug("Second report")
    x, y = [ a.topic_id, b.topic_id ].sort
    create(:triage_link, topic_id: x, other_topic_id: y)
    get "/dashboard/bugs", params: { tab: "clusters" }
    expect(page.text.squish).to include("2 threads", "First report", "Second report", "Related clusters (1)")
  end

  it "links fix-together threads from the clusters tab" do
    a = bug("First report")
    b = bug("Second report")
    bug("Third report")
    x, y = [ a.topic_id, b.topic_id ].sort
    create(:triage_link, topic_id: x, other_topic_id: y, relation: "fix_together")
    get "/dashboard/bugs", params: { tab: "clusters", verdict: "confirmed_bug" }
    link = page.css("a").find { |l| l.text.include?("fix-together") }
    expect(link.text.squish).to eq("Threads with fix-together links: 2")
    expect(link["href"]).to eq("/dashboard/bugs?relation=fix_together&verdict=confirmed_bug")
  end

  it "redirects old urls with query" do
    get "/bugs?verdict=confirmed_bug&tab=changes"
    expect(response).to redirect_to("/dashboard/bugs?verdict=confirmed_bug&tab=changes")
    expect(response).to have_http_status(:moved_permanently)
    get "/bugs/changes"
    expect(response).to redirect_to("/dashboard/bugs/changes")
    get "/bugs/random?verdict=x"
    expect(response).to redirect_to("/dashboard/bugs/random?verdict=x")
  end

  describe "random" do
    it "opens an unchecked thread" do
      bug("Agreed thread", human: true, endorsement_count: 1)
      fresh = bug("Fresh thread")
      get "/dashboard/bugs/random"
      expect(response).to redirect_to("/topics/#{fresh.topic_id}?triage=open")
    end

    it "keeps the filters" do
      bug("Fresh thread")
      get "/dashboard/bugs/random", params: { verdict: "needs_info" }
      expect(response).to redirect_to("/dashboard/bugs?verdict=needs_info")
      expect(flash[:notice]).to eq("No unchecked bug matches these filters")
    end

    it "skips held threads for members" do
      held = bug("Secret overflow")
      create(:triage_hold, topic: held.topic, reason: "security")
      get "/dashboard/bugs/random"
      expect(response).to redirect_to("/dashboard/bugs")
    end
  end

  describe "held threads" do
    before do
      held = bug("Secret overflow", impact: "high")
      create(:triage_hold, topic: held.topic, reason: "security")
      create(:wiki_edit, topic: held.topic, user: alice)
      bug("Public bug")
    end

    it "does not show them or count them for anonymous or members" do
      [ nil, alice ].each do |user|
        sign_in_as(user) if user
        get "/dashboard/bugs", params: { tab: "statistics" }
        text = page.text.squish
        expect(text).not_to include("Secret overflow", "held thread")
        expect(text).to include("Threads (1)", "1 open confirmed bug -", "1 triaged thread")
        get "/dashboard/bugs", params: { tab: "changes" }
        expect(response.body).not_to include("alice agreed")
        get "/dashboard/bugs/changes"
        expect(response.body).not_to include("alice agreed")
      end
    end

    it "does not leak a held thread linked to a visible one" do
      visible = BugState.joins(:topic).find_by!(topics: { title: "Public bug" })
      held = BugState.joins(:topic).find_by!(topics: { title: "Secret overflow" })
      a, b = [ visible.topic_id, held.topic_id ].sort
      create(:triage_link, topic_id: a, other_topic_id: b)
      create(:wiki_edit, topic: visible.topic, user: alice, kind: "link_add", diff: { "other_topic_id" => held.topic_id })
      sign_in_as(alice)
      %w[threads statistics changes clusters].each do |tab|
        get "/dashboard/bugs", params: { tab: tab }
        expect(response.body).not_to include("Secret overflow", "held thread")
      end
      get "/dashboard/bugs/changes"
      expect(response.body).not_to include("Secret overflow")
    end

    it "shows them to admins" do
      sign_in_as(admin)
      get "/dashboard/bugs"
      expect(page.text.squish).to include("Secret overflow", "1 held thread", "Threads (2)")
      get "/dashboard/bugs", params: { tab: "statistics" }
      expect(page.text.squish).to include("2 open confirmed bugs")
      get "/dashboard/bugs/changes"
      expect(response.body).to include("alice agreed")
    end
  end

  it "lists agreements on the changes page" do
    state = bug("Crash in hash join")
    create(:wiki_edit, topic: state.topic, user: alice)
    get "/dashboard/bugs/changes"
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("alice agreed", "/topics/#{state.topic_id}?triage=open")
  end

  describe "search" do
    def ids
      response.parsed_body.map { |r| r["id"] }
    end

    it "thread search hides held threads" do
      sign_in_as(create(:user))
      open_bug = seeded.tap { |s| s.topic.update!(title: "Crash in hash join") }
      seeded.tap { |s| s.topic.update!(title: "Crash in held thing"); create(:triage_hold, topic: s.topic) }
      get threads_bugs_path(q: "crash")
      expect(ids).to eq([ open_bug.topic_id ])
    end

    it "returns id, title and verdict" do
      sign_in_as(alice)
      state = seeded(verdict: "needs_info").tap { |s| s.topic.update!(title: "Crash in hash join") }
      get threads_bugs_path(q: "HASH")
      expect(response.parsed_body).to eq([ { "id" => state.topic_id, "title" => "Crash in hash join", "verdict" => "needs_info" } ])
    end

    it "matches digits and pasted urls by id, id match first" do
      sign_in_as(alice)
      target = seeded.tap { |s| s.topic.update!(title: "Old one") }
      other = seeded.tap { |s| s.topic.update!(title: "Mentions #{target.topic_id} in title") }
      get threads_bugs_path(q: target.topic_id.to_s)
      expect(ids).to eq([ target.topic_id, other.topic_id ])
      get threads_bugs_path(q: "https://example.org/topics/#{target.topic_id}?triage=open")
      expect(ids).to eq([ target.topic_id ])
    end

    it "does not find untriaged threads by id" do
      sign_in_as(alice)
      topic = create(:topic, title: "No triage")
      get threads_bugs_path(q: topic.id.to_s)
      expect(ids).to eq([])
    end

    it "drops the excluded thread" do
      sign_in_as(alice)
      a = seeded.tap { |s| s.topic.update!(title: "Crash one") }
      b = seeded.tap { |s| s.topic.update!(title: "Crash two") }
      get threads_bugs_path(q: "crash", exclude: a.topic_id)
      expect(ids).to eq([ b.topic_id ])
    end

    it "skips merged threads" do
      sign_in_as(alice)
      a = seeded.tap { |s| s.topic.update!(title: "Crash one") }
      b = seeded.tap { |s| s.topic.update!(title: "Crash two", merged_into_topic_id: a.topic_id) }
      get threads_bugs_path(q: "crash")
      expect(ids).to eq([ a.topic_id ])
    end

    it "orders by newest topic and caps at 10" do
      sign_in_as(alice)
      states = 12.times.map { |i| seeded.tap { |s| s.topic.update!(title: "Crash #{i}", created_at: i.days.ago) } }
      get threads_bugs_path(q: "crash")
      expect(ids).to eq(states.first(10).map(&:topic_id))
    end

    it "returns nothing for a blank query" do
      sign_in_as(alice)
      seeded
      get threads_bugs_path(q: " ")
      expect(response.parsed_body).to eq([])
      get groups_bugs_path
      expect(response.parsed_body).to eq([ { "id" => nil, "name" => "No group" } ])
    end

    it "escapes like wildcards" do
      sign_in_as(alice)
      seeded.tap { |s| s.topic.update!(title: "Crash") }
      get threads_bugs_path(q: "%")
      expect(ids).to eq([])
    end

    it "group search carries a display label" do
      sign_in_as(alice)
      area = create(:feature_group, name: "Replication", area: true)
      child = create(:feature_group, name: "Slots tuning", parent: area)
      get groups_bugs_path(q: "slots")
      expect(response.parsed_body).to eq([
        { "id" => child.id, "name" => "Slots tuning", "slug" => child.slug, "label" => "Replication \u203a Slots tuning" }
      ])
    end

    it "group search returns live groups by name" do
      sign_in_as(alice)
      zeta = create(:feature_group, name: "Zeta joins")
      alpha = create(:feature_group, name: "Alpha joins")
      create(:feature_group, name: "Merged joins", merged_into: alpha)
      create(:feature_group, name: "Vacuum")
      get groups_bugs_path(q: "JOIN")
      expect(response.parsed_body).to eq([
        { "id" => alpha.id, "name" => "Alpha joins", "slug" => alpha.slug, "label" => "Alpha joins" },
        { "id" => zeta.id, "name" => "Zeta joins", "slug" => zeta.slug, "label" => "Zeta joins" }
      ])
    end

    it "group search leaves categories out" do
      sign_in_as(alice)
      cat = create(:feature_group, name: "Replication and backup", category: true)
      area = create(:feature_group, name: "Replication", area: true, parent: cat)
      get groups_bugs_path(q: "replication")
      expect(response.parsed_body).to eq([
        { "id" => area.id, "name" => "Replication", "slug" => area.slug, "label" => "Replication" }
      ])
    end

    it "redirects anonymous users to sign in" do
      get threads_bugs_path(q: "crash")
      expect(response).to redirect_to(new_session_path)
      get groups_bugs_path(q: "crash")
      expect(response).to redirect_to(new_session_path)
    end
  end

  it "shows areas in the categorization card and sidebar" do
    area = create(:feature_group, name: "Replication", area: true)
    child = create(:feature_group, name: "Slots tuning", parent: area)
    create(:feature_group_topic, feature_group: child, topic: bug("Slot crash").topic)
    bug("Plain crash")
    get "/dashboard/bugs", params: { tab: "statistics" }
    card = page.css("section.bug-card").find { |c| c.at_css("h2")&.text == "Areas" }
    expect(card).to be_present
    expect(card.css("a").map { |a| a.text.squish }).to include("1 without an area")
    expect(card.at_css("a[href*='group=#{area.slug}']")).to be_present
    options = page.css("select[name=group] option").map { |o| [ o.text, o["value"] ] }
    expect(options).to eq([ [ "All", "" ], [ "No area", "none" ], [ "Replication", area.slug ], [ "Replication \u203a Slots tuning", child.slug ] ])
    expect(page.at_css("label[for=bug-filter-group]").text).to eq("Area or group")
  end

  it "rolls areas up by category in the card and offers categories in the sidebar" do
    cat = create(:feature_group, name: "Replication and backup", category: true)
    area = create(:feature_group, name: "Replication", area: true, parent: cat)
    child = create(:feature_group, name: "Slots tuning", parent: area)
    loose = create(:feature_group, name: "Free area", area: true)
    create(:feature_group_topic, feature_group: child, topic: bug("Slot crash").topic)
    create(:feature_group_topic, feature_group: loose, topic: bug("Loose crash").topic)
    get "/dashboard/bugs", params: { tab: "statistics" }
    card = page.css("section.bug-card").find { |c| c.at_css("h2")&.text == "Areas" }
    expect(card.at_css("a[href*='group=#{cat.slug}']")).to be_present
    expect(card.at_css("a[href*='group=#{area.slug}']")).to be_present
    expect(card.at_css("a[href*='group=#{loose.slug}']")).to be_present
    expect(card.text.index("Replication and backup")).to be < card.text.index("Free area")
    options = page.css("select[name=group] option").map { |o| [ o.text, o["value"] ] }
    expect(options).to eq([ [ "All", "" ], [ "No area", "none" ], [ "Replication and backup (category)", cat.slug ],
                            [ "Free area", loose.slug ], [ "Replication", area.slug ], [ "Replication \u203a Slots tuning", child.slug ] ])
  end

  it "adds a nav link" do
    get "/dashboard/bugs"
    expect(response.body).to include(%(href="/dashboard/bugs"))
  end
end
