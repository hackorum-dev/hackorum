require "rails_helper"

RSpec.describe FeatureStats::Page do
  let(:from) { Time.utc(2026, 6, 1) }
  let!(:beta19) { create(:release_tag, name: "REL_19_BETA1", released_at: from) }
  let(:cycle) { FeatureStats::Cycles.current }
  let(:group) { create(:feature_group, name: "Slot sync") }
  let(:admin) { create(:user, admin: true) }

  def thread(title: "T", kind: "feature", cycle_key: "pg20", **facts)
    topic = create(:topic, title: title, last_message_at: Time.utc(2026, 7, 1))
    create(:classification_state, topic: topic, kind: kind, size: ("minor" if kind == "feature"), enhancement: (false if kind == "feature"))
    create(:feature_group_topic, topic: topic, feature_group: group)
    FeatureThreadCycle.create!({ topic: topic, cycle: cycle_key, messages: 5, refreshed_at: Time.current,
                                 last_message_at: Time.utc(2026, 7, 1) }.merge(facts))
    topic
  end

  def page(user: nil) = described_class.new(group, user: user, cycle: cycle)

  def bug(title, held: false)
    topic = create(:topic, title: title)
    create(:classification_state, topic: topic, kind: "bug")
    create(:feature_group_topic, topic: topic, feature_group: group)
    create(:bug_state, topic: topic)
    create(:bug_thread, topic: topic)
    create(:triage_run, topic: topic)
    create(:triage_hold, topic: topic) if held
    topic
  end

  it "bug numbers skip threads a human classified as a non-bug kind" do
    shown = bug("Visible bug")
    gone = bug("Docs now")
    ClassificationState.find_by(topic_id: gone.id).update!(kind: "docs", human: true)
    expect(page.open_bugs.map { |r| r[:topic] }).to eq([ shown ])
    expect(page(user: admin).open_bugs(all: true).map { |r| r[:topic] }).to eq([ shown ])
    expect(page.kpis[:open_bugs]).to eq(1)
  end

  it "history keeps classification rows of held threads" do
    held = bug("Held bug", held: true)
    create(:feature_group_topic, topic: held, feature_group: group) unless FeatureGroupTopic.exists?(topic_id: held.id)
    edit = Wiki::Log.record!(domain: "classification", topic_id: held.id, kind: "edit", user: create(:user), diff: { "kind" => [ "bug", "docs" ] })
    expect(page.history.map(&:id)).to include(edit.id)
  end

  it "open bugs hide held threads" do
    shown = bug("Visible bug")
    held = bug("Held bug", held: true)
    expect(page.open_bugs.map { |r| r[:topic] }).to include(shown)
    expect(page.open_bugs.map { |r| r[:topic] }).not_to include(held)
    expect(page(user: admin).open_bugs.map { |r| r[:topic] }).to include(held)
    expect(page.kpis[:open_bugs]).to eq(1)
  end

  it "wip lists only current-cycle feature threads" do
    mine = thread(title: "Current")
    thread(title: "Old", cycle_key: "pg19")
    thread(title: "Refactor", kind: "refactor")
    expect(page.wip.map { |r| r[:topic] }).to eq([ mine ])
    expect(page.kpis).to include(feature_threads: 1)
  end

  it "wip sorts by people by default, with selectable sorts" do
    few = thread(title: "Few", people: 1, messages: 50)
    many = thread(title: "Many", people: 5, messages: 10)
    ClassificationState.find_by(topic_id: few.id).update!(size: "major")
    tie = thread(title: "Tie", people: 5, messages: 20, last_message_at: Time.utc(2026, 8, 1))
    expect(page.wip.map { |r| r[:topic] }).to eq([ tie, many, few ])
    expect(page.wip(sort: "messages").map { |r| r[:topic] }).to eq([ few, tie, many ])
    expect(page.wip(sort: "last").map { |r| r[:topic] }.first).to eq(tie)
    expect(page.wip(sort: "size").map { |r| r[:topic] }.first).to eq(few)
    expect(page.wip(sort: "bogus").map { |r| r[:topic] }).to eq([ tie, many, few ])
  end

  it "wip flags no committer reply" do
    thread(patch_messages: 2, committer_messages: 0)
    expect(page.wip.first).to include(no_committer_reply: true)
  end

  it "threads table paginates 25 and sorts by last" do
    27.times { |i| create(:feature_group_topic, feature_group: group, topic: create(:topic, title: "N#{i}", last_message_at: i.days.ago)) }
    rel = page.threads(tab: "all", sort: "last", dir: "desc", page: 1)
    expect(rel.to_a.size).to eq(25)
    expect(rel.total_count).to eq(27)
    expect(rel.first.title).to eq("N0")
    asc = page.threads(tab: "all", sort: "last", dir: "asc", page: 2)
    expect(asc.to_a.size).to eq(2)
  end

  it "commitfest counts only non-zero statuses" do
    topic = thread
    cf = create(:commitfest)
    patch = create(:commitfest_patch)
    create(:commitfest_patch_topic, commitfest_patch: patch, topic: topic)
    create(:commitfest_patch_commitfest, commitfest: cf, commitfest_patch: patch, status: "Needs review")
    done = create(:commitfest_patch)
    create(:commitfest_patch_topic, commitfest_patch: done, topic: topic)
    create(:commitfest_patch_commitfest, commitfest: cf, commitfest_patch: done, status: "Committed")
    expect(page.kpis[:commitfest]).to eq("Needs review" => 1)
  end

  it "builds with no threads" do
    p = page
    expect(p.kpis).to include(feature_threads: 0, open_bugs: 0, commits: 0)
    expect(p.wip).to eq([])
    expect(p.threads(tab: "all", sort: "last", dir: "desc", page: 1).to_a).to eq([])
  end

  describe "chips" do
    it "claims only what commits back up" do
      thread
      create(:feature_group_version, feature_group: group, major: 13, status: "shipped", role: "new")
      create(:feature_group_version, feature_group: group, major: 16, status: "shipped", role: "improved")
      create(:feature_group_version, feature_group: group, major: 18, status: "worked-on", role: "new")
      texts = page.chips.map { |c| c[:text] }
      expect(texts).to include("Active in #{cycle.label}", "Committed in PG13, PG16", a_string_starting_with("Worked on since 20"))
      expect(texts.join).not_to match(/New in|Improved in|PG18/)
    end

    it "has no committed badge with only worked-on versions" do
      thread
      create(:feature_group_version, feature_group: group, major: 18, status: "worked-on", role: "new")
      expect(page.chips.map { |c| c[:text] }.join).not_to match(/Committed in|New in/)
    end
  end

  describe "related and peers" do
    let(:area) { create(:feature_group, name: "Replication", area: true) }
    let(:group) { create(:feature_group, name: "Slot sync", parent: area) }
    let!(:quiet) { create(:feature_group, name: "Aaa quiet", parent: area) }
    let!(:busy) { create(:feature_group, name: "Zzz busy", parent: area) }
    let!(:linked_sibling) { create(:feature_group, name: "Linked sibling", parent: area) }
    let!(:elsewhere) { create(:feature_group, name: "Elsewhere") }

    def link(from, other_group)
      other = create(:topic)
      create(:feature_group_topic, topic: other, feature_group: other_group)
      create(:topic_link, topic: from, other_topic: other)
    end

    it "lists link-based related only and every other sibling once with activity" do
      mine = thread
      link(mine, elsewhere)
      link(mine, elsewhere)
      link(mine, linked_sibling)
      t = create(:topic)
      create(:classification_state, topic: t, kind: "feature", size: "minor", enhancement: false)
      create(:feature_group_topic, topic: t, feature_group: busy)
      FeatureThreadCycle.create!(topic: t, cycle: "pg20", messages: 2, refreshed_at: Time.current)
      pg = page
      expect(pg.related.map { |g, r| [ g.name, r ] }).to eq([ [ "Elsewhere", "2 thread links" ], [ "Linked sibling", "1 thread link" ] ])
      expect(pg.area_peers.map { |g, n| [ g.name, n ] }).to eq([ [ "Zzz busy", 1 ], [ "Aaa quiet", 0 ] ])
    end

    it "has no related without links" do
      expect(page.related).to eq([])
      expect(page.area_peers.size).to eq(3)
    end

    it "area peers are its children with activity" do
      t = create(:topic)
      create(:classification_state, topic: t, kind: "feature", size: "minor", enhancement: false)
      create(:feature_group_topic, topic: t, feature_group: quiet)
      FeatureThreadCycle.create!(topic: t, cycle: "pg20", messages: 2, refreshed_at: Time.current)
      group
      peers = described_class.new(area, cycle: cycle).area_peers
      expect(peers.map { |g, n| [ g.name, n ] }.first).to eq([ "Aaa quiet", 1 ])
      expect(peers.map { |g, _| g.name }).to include("Slot sync", "Zzz busy")
    end
  end

  describe "ancestors and size sort" do
    let(:cat) { create(:feature_group, name: "Cat", category: true) }
    let(:area) { create(:feature_group, name: "Planner", area: true, parent: cat) }
    let(:group) { create(:feature_group, name: "UniqueKey", parent: area) }

    it "keeps the own area out of related" do
      mine = thread
      [ area, create(:feature_group, name: "Elsewhere") ].each do |g|
        other = create(:topic)
        create(:feature_group_topic, topic: other, feature_group: g)
        create(:topic_link, topic: mine, other_topic: other)
      end
      expect(page.related.map { |g, _| g.name }).to eq([ "Elsewhere" ])
    end

    it "sorts unsized threads last in both directions" do
      sized = thread(title: "Sized")
      bare = create(:topic, title: "Bare")
      create(:classification_state, topic: bare, kind: "docs")
      create(:feature_group_topic, topic: bare, feature_group: group)
      %w[asc desc].each do |dir|
        expect(page.threads(sort: "size", dir: dir).to_a).to eq([ sized, bare ])
      end
    end
  end
end
