require "rails_helper"

RSpec.describe FeatureStats::Dashboard do
  let(:from) { Time.utc(2026, 6, 1) }
  let(:cycle) { FeatureStats::Cycle.new(key: "pg20", label: "PG20", starts_at: from, ends_at: nil) }
  let!(:cat_a) { create(:feature_group, name: "Cat A", category: true) }
  let!(:cat_b) { create(:feature_group, name: "Cat B", category: true) }
  let!(:area_a1) { create(:feature_group, name: "Area A1", area: true, parent: cat_a) }
  let!(:area_a2) { create(:feature_group, name: "Area A2", area: true, parent: cat_a) }
  let!(:area_b1) { create(:feature_group, name: "Area B1", area: true, parent: cat_b) }
  let!(:group_1) { create(:feature_group, name: "Group 1", parent: area_a1) }
  let!(:group_2) { create(:feature_group, name: "Group 2", parent: area_a1) }

  def thread(group, kind: "feature", messages: 3, **facts)
    topic = create(:topic)
    create(:classification_state, topic: topic, kind: kind, size: ("minor" if %w[feature performance].include?(kind)),
                                  enhancement: (false if %w[feature performance].include?(kind)))
    create(:feature_group_topic, topic: topic, feature_group: group) if group
    FeatureThreadCycle.create!({ topic: topic, cycle: "pg20", messages: messages, refreshed_at: Time.current }.merge(facts))
    topic
  end

  def person_row(topic, person, messages, committer: false)
    FeatureThreadCyclePerson.create!(topic: topic, cycle: "pg20", person: person, messages: messages, committer: committer)
  end

  def dash(node: nil, user: nil) = described_class.new(cycle: cycle, node: node, user: user)

  it "kpis count feature threads in the cycle only" do
    a = thread(group_1, started_in_cycle: true, people: 2, committer_messages: 1, patch_messages: 1, commits: 1)
    thread(group_2, patch_messages: 2)
    thread(group_2, kind: "refactor")
    FeatureThreadCycle.create!(topic: create(:topic), cycle: "pg19", messages: 1, refreshed_at: Time.current)
    p1 = create(:person)
    p2 = create(:person)
    person_row(a, p1, 2)
    person_row(a, p2, 1, committer: true)
    expect(dash.kpis).to include(feature_threads: 2, started: 1, people: 2, committers: 1, committer_replied: 1,
                                 patch_no_committer: 1, committed_threads: 1, commits: 1)
  end

  it "boxes sorted by feature threads with no area last" do
    thread(group_1)
    thread(area_b1)
    thread(area_b1)
    thread(nil)
    thread(nil)
    thread(nil)
    boxes = dash.boxes
    expect(boxes.map { |b| b.node&.name }).to eq([ "Cat B", "Cat A", nil ])
    expect(boxes.map(&:feature_threads)).to eq([ 2, 1, 3 ])
    expect(boxes.first.children_count).to eq(1)
  end

  it "no area yet includes unparented groups" do
    loose = create(:feature_group, name: "Loose")
    thread(loose)
    expect(dash.boxes.map { |b| b.node&.name }).to eq([ nil ])
  end

  it "zoom into a category gives area boxes" do
    thread(group_1)
    thread(group_2)
    thread(area_a2)
    thread(area_b1)
    boxes = dash(node: cat_a).boxes
    expect(boxes.map { |b| [ b.node.name, b.feature_threads ] }).to eq([ [ "Area A1", 2 ], [ "Area A2", 1 ] ])
    expect(boxes.first.top_children.map { |c| [ c[0].name, c[1] ] }).to match_array([ [ "Group 1", 1 ], [ "Group 2", 1 ] ])
    expect(dash(node: cat_a).kpis[:feature_threads]).to eq(3)
  end

  it "category zoom routes unparented threads to a direct box, never a nil box" do
    thread(group_1)
    stray = thread(nil)
    FeatureGroupTopic.new(topic: stray, feature_group: cat_a, source: "llm").save!(validate: false)
    boxes = dash(node: cat_a).boxes
    expect(boxes.map { |b| [ b.node&.name, b.direct ] }).to match_array([ [ "Area A1", false ], [ "Cat A", true ] ])
  end

  it "zoom into an area adds a direct box" do
    thread(group_1)
    thread(area_a1)
    boxes = dash(node: area_a1).boxes
    expect(boxes.map { |b| [ b.node.name, b.direct ] }).to match_array([ [ "Group 1", false ], [ "Area A1", true ] ])
  end

  it "kind messages split by state kind" do
    thread(group_1, messages: 5)
    thread(group_1, kind: "performance", messages: 2)
    box = dash.boxes.first
    expect(box.kind_messages).to eq("feature" => 5, "performance" => 2)
  end

  it "box messages, kind split, share and people cover all classified kinds" do
    a = thread(group_1, messages: 4)
    b = thread(group_1, kind: "refactor", messages: 6)
    bare = create(:topic)
    create(:feature_group_topic, topic: bare, feature_group: group_1)
    FeatureThreadCycle.create!(topic: bare, cycle: "pg20", messages: 10, refreshed_at: Time.current)
    shared = create(:person)
    person_row(a, shared, 2)
    person_row(b, shared, 3)
    person_row(b, create(:person), 3)
    box = dash.boxes.first
    expect(box).to have_attributes(feature_threads: 1, total_messages: 10, people_count: 2)
    expect(box.kind_messages).to eq("feature" => 4, "refactor" => 6)
    expect(dash.kpis[:feature_threads]).to eq(1)
  end

  it "ignores topics without a classification state everywhere" do
    thread(group_1, messages: 3)
    bare = create(:topic)
    FeatureThreadCycle.create!(topic: bare, cycle: "pg20", messages: 50, refreshed_at: Time.current)
    person_row(bare, create(:person), 5)
    boxes = dash.boxes
    expect(boxes.map { |b| b.node&.name }).to eq([ "Cat A" ])
    expect(boxes.first).to have_attributes(total_messages: 3, people_count: 0)
  end

  it "classified topic without membership lands in the no-area box" do
    thread(nil, messages: 4)
    bare = create(:topic)
    FeatureThreadCycle.create!(topic: bare, cycle: "pg20", messages: 50, refreshed_at: Time.current)
    boxes = dash.boxes
    expect(boxes.map(&:node)).to eq([ nil ])
    expect(boxes.first).to have_attributes(total_messages: 4, kind_messages: { "feature" => 4 })
  end

  it "top people lists feature thread messages with committer flag" do
    t = thread(group_1)
    boss = create(:person)
    person_row(t, boss, 7, committer: true)
    person_row(t, create(:person), 2)
    box = dash.boxes.first
    expect(box.people_count).to eq(2)
    expect(box.top_people.first).to eq([ boss, true, 7 ])
  end

  describe "bug numbers" do
    def bug(group, reported_at: from + 1.day, fixed_at: nil, impact: "high", verdict: "confirmed_bug", held: false)
      topic = create(:topic)
      create(:feature_group_topic, topic: topic, feature_group: group)
      create(:bug_thread, topic: topic, reported_at: reported_at, fixed_at: fixed_at)
      run = create(:triage_run, topic: topic)
      create(:bug_state, topic: topic, triage_run: run, verdict: verdict, impact: impact)
      create(:triage_hold, topic: topic) if held
      topic
    end

    it "use reported in cycle and fixed in cycle" do
      bug(group_1, impact: "high")
      bug(group_1, impact: "medium")
      bug(group_1, impact: "low")
      bug(group_1, reported_at: from - 5.days)
      bug(group_1, verdict: "likely_not_a_bug")
      bug(group_1, fixed_at: from + 2.days)
      bug(group_1, reported_at: from - 20.days, fixed_at: from + 3.days)
      thread(group_1)
      expect(dash.kpis).to include(open_bugs: 3, open_high: 1, open_medium: 1, closed_bugs: 2)
      box = dash.boxes.first
      expect(box).to have_attributes(open_bugs: 3, open_high: 1, open_medium: 1, closed_bugs: 2)
    end

    it "no area box matches the group=none bug filter, unparented groups included" do
      loose = create(:feature_group, name: "Loose")
      in_loose = bug(loose)
      in_none = bug(nil)
      in_area = bug(group_1)
      box = dash.boxes.find { |b| b.node.nil? }
      expect(box.open_bugs).to eq(2)
      listed = Bugs::Filter.new(group: "none").apply(BugState.all).pluck(:topic_id)
      expect(listed).to contain_exactly(in_loose.id, in_none.id)
      expect(listed).not_to include(in_area.id)
    end

    it "skip threads a human classified as a non-bug kind" do
      keep = bug(group_1)
      create(:classification_state, topic: keep, kind: "bug", not_a_bug: true, human: true)
      gone = bug(group_1)
      create(:classification_state, topic: gone, kind: "docs", human: true)
      llm = bug(group_1)
      create(:classification_state, topic: llm, kind: "docs")
      gone_closed = bug(group_1, fixed_at: from + 2.days)
      create(:classification_state, topic: gone_closed, kind: "docs", human: true)
      [ nil, create(:user, admin: true) ].each do |user|
        expect(dash(user: user).kpis).to include(open_bugs: 2, closed_bugs: 0)
      end
    end

    it "closed bugs hide unpublished triage but keep never-triaged threads" do
      bug(group_1, fixed_at: from + 2.days)
      hidden = bug(group_1, fixed_at: from + 2.days)
      TriageRun.where(topic_id: hidden.id).update_all(held: "security", released_at: nil)
      untriaged = create(:topic)
      create(:feature_group_topic, topic: untriaged, feature_group: group_1)
      create(:bug_thread, topic: untriaged, reported_at: from - 9.days, fixed_at: from + 2.days)
      expect(dash(user: create(:user)).kpis[:closed_bugs]).to eq(2)
      expect(dash(user: create(:user, admin: true)).kpis[:closed_bugs]).to eq(3)
    end

    it "skip held threads" do
      bug(group_1)
      bug(group_1, held: true)
      bug(group_1, held: true, fixed_at: from + 2.days)
      member = create(:user)
      admin = create(:user, admin: true)
      expect(dash(user: member).kpis).to include(open_bugs: 1, closed_bugs: 0)
      expect(dash(user: admin).kpis).to include(open_bugs: 2, closed_bugs: 1)
    end
  end

  describe "tabs" do
    it "committer involved tab excludes committed threads" do
      keep = thread(group_1, committer_messages: 2, patch_messages: 1)
      thread(group_1, committer_messages: 2, patch_messages: 1, commits: 1)
      thread(group_1, committer_messages: 2, patch_messages: 0)
      expect(dash.threads(tab: "committer_involved", page: 1).map(&:topic_id)).to eq([ keep.id ])
    end

    it "no committer reply tab needs a patch" do
      keep = thread(group_1, patch_messages: 1)
      thread(group_1, patch_messages: 0)
      thread(group_1, patch_messages: 1, committer_messages: 1)
      expect(dash.threads(tab: "no_committer", page: 1).map(&:topic_id)).to eq([ keep.id ])
    end

    it "counts and pages" do
      thread(group_1, started_in_cycle: true)
      thread(group_1, commits: 1)
      thread(group_2)
      d = dash(node: area_a1)
      expect(d.tab_counts).to eq("committer_involved" => 0, "no_committer" => 0, "started" => 1, "committed" => 1, "all" => 3)
      page = d.threads(tab: "all", page: 1)
      expect(page.total_count).to eq(3)
      expect(page.limit_value).to eq(25)
    end
  end

  it "monthly stacks messages by box" do
    t = thread(group_1)
    create(:message, topic: t, created_at: from + 2.days)
    create(:message, topic: t, created_at: from + 40.days)
    create(:message, topic: t, created_at: from - 40.days)
    m = dash.monthly
    expect(m[:months].first).to eq("2026-06")
    expect(m[:series].map { |s| s[:name] }).to eq([ "Cat A" ])
    expect(m[:series].first[:data].first(2)).to eq([ 1, 1 ])
  end

  it "recent changes list classification and tree edits in the zoom" do
    t = thread(group_1)
    other = thread(area_b1)
    mine = create(:wiki_edit, topic: t, kind: "group_merge")
    create(:wiki_edit, topic: other, kind: "group_merge")
    tree = WikiEdit.create!(domain: "tree", feature_group: group_1, kind: "merge", user: create(:user))
    expect(dash(node: area_a1).recent_changes.map(&:id)).to match_array([ mine.id, tree.id ])
  end

  describe "size filter" do
    it "counts sizes per box and filters tabs" do
      big = thread(group_1)
      ClassificationState.find_by(topic_id: big.id).update!(size: "major")
      thread(group_1)
      expect(dash.boxes.first.sizes).to eq("major" => 1, "minor" => 1)
      d = dash(node: area_a1)
      expect(d.threads(tab: "all", size: "major").map(&:topic_id)).to eq([ big.id ])
      expect(d.tab_counts(size: "major")["all"]).to eq(1)
      expect(d.tab_counts["all"]).to eq(2)
    end
  end

  describe "#bubbles" do
    it "root nests areas in categories with summed metrics" do
      a = thread(group_1, messages: 4, commits: 1, started_in_cycle: true)
      thread(area_a2, messages: 2)
      thread(area_b1, messages: 1)
      p1 = create(:person)
      person_row(a, p1, 4, committer: true)
      roots = dash.bubbles
      expect(roots.map(&:name)).to eq([ "Cat A", "Cat B" ])
      cat = roots.first
      expect(cat.key).to eq("fg-#{cat_a.id}")
      expect(cat.kind).to eq("category")
      expect(cat.metrics).to eq(messages: 6, threads: 2, people: 1, committers: 1, commits: 1, started: 1)
      expect(cat.children.map { |c| [ c.name, c.kind, c.metrics[:messages] ] }).to eq([ [ "Area A1", "area", 4 ], [ "Area A2", "area", 2 ] ])
    end

    it "no area yet has no children" do
      thread(nil)
      expect(dash.bubbles.map { |b| [ b.key, b.kind, b.children ] }).to eq([ [ "none", "none", [] ] ])
    end

    it "category zoom puts groups and a placed directly child in areas" do
      thread(group_1)
      thread(area_a1)
      area = dash(node: cat_a).bubbles.find { |b| b.node == area_a1 }
      expect(area.children.map { |c| [ c.key, c.kind ] }).to match_array([ [ "fg-#{group_1.id}", "group" ], [ "direct-#{area_a1.id}", "direct" ] ])
    end

    it "area zoom puts threads in groups" do
      t = thread(group_1, messages: 7)
      roots = dash(node: area_a1).bubbles
      child = roots.find { |b| b.node == group_1 }.children.sole
      expect([ child.key, child.kind, child.topic_id, child.name, child.metrics[:threads] ]).to eq([ "topic-#{t.id}", "thread", t.id, t.title, 1 ])
    end

    it "group zoom keeps the group kind" do
      thread(group_1)
      expect(dash(node: group_1).bubbles.map { |b| [ b.key, b.kind ] }).to eq([ [ "fg-#{group_1.id}", "group" ] ])
    end

    it "skips non feature kinds" do
      thread(group_1, kind: "refactor")
      expect(dash.bubbles).to be_empty
    end
  end
end
