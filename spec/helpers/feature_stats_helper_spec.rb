require "rails_helper"

RSpec.describe FeatureStatsHelper, type: :helper do
  let(:area) { create(:feature_group, name: "Replication", area: true) }
  let(:group) { create(:feature_group, name: "Slot sync", parent: area) }

  def apply(topic, to, at: Time.utc(2026, 12, 10, 12), kind: "tree_apply")
    create(:wiki_edit, domain: "classification", topic: topic, kind: kind, user: nil, endorses: false,
                       diff: { "feature_group_id" => [ nil, to.id ] }, created_at: at)
  end

  it "names system rows instead of someone" do
    topic = create(:topic)
    names = { "tree_apply" => "Area pass", "group_merge" => "Admin merge", "group_auto" => "Area pass" }
    names.each do |kind, name|
      edit = apply(topic, group, kind: kind)
      expect(helper.feature_edit_actor(edit)).to eq(name)
      expect(helper.feature_change_line(edit)).not_to include("someone")
    end
    rerun = create(:wiki_edit, domain: "classification", topic: topic, kind: "llm_rerun", user: nil, diff: {})
    expect(helper.feature_edit_actor(rerun)).to eq("LLM re-run")
    human = create(:wiki_edit, domain: "classification", topic: topic, kind: "edit")
    expect(helper.feature_edit_actor(human)).to eq(human.user.username)
  end

  it "names tree system rows in the group edit line" do
    edit = WikiEdit.create!(domain: "tree", feature_group: group, kind: "tree_apply", user: nil, diff: {})
    expect(helper.feature_group_edit_line(edit)).to eq("Area pass changed it")
    expect(helper.feature_group_edit_line(edit)).not_to match(/someone/i)
  end

  it "groups consecutive system rows of one kind and day" do
    a, b, c = Array.new(3) { create(:topic) }
    edits = [ apply(a, group), apply(b, group), apply(c, area, at: Time.utc(2026, 12, 9, 12)),
              create(:wiki_edit, domain: "classification", topic: a, kind: "edit", user: create(:user)) ]
    entries = helper.feature_history_entries(edits, ids: [ group.id ])
    expect(entries.map { |e| e[:edits].size }).to eq([ 2, 1, 1 ])
    expect(entries.first[:summary]).to eq("Area pass, Dec 10: placed 2 threads here")
    expect(entries[1][:summary]).to be_nil
  end

  it "summarizes moves away and unscoped moves" do
    a, b = Array.new(2) { create(:topic) }
    edits = [ apply(a, group), apply(b, area) ]
    expect(helper.feature_history_entries(edits, ids: [ group.id ]).first[:summary])
      .to eq("Area pass, Dec 10: placed 1 thread here, moved 1 thread away")
    expect(helper.feature_history_entries(edits).first[:summary]).to eq("Area pass, Dec 10: moved 2 threads")
  end

  it "keeps person rows one line each" do
    user = create(:user)
    edits = Array.new(2) { create(:wiki_edit, domain: "classification", topic: create(:topic), kind: "edit", user: user) }
    expect(helper.feature_history_entries(edits).size).to eq(2)
  end

  it "renders the bug line with spaces" do
    assign(:cycle, FeatureStats::Cycles.last90)
    text = Capybara.string(helper.feature_bug_line("x", open: 182, high: 33, medium: 63, closed: 314)).text
    expect(text).to eq("Bugs: 182 open (33 high, 63 medium), 314 closed this cycle")
  end

  it "links areas to the zoom and features to the page" do
    assign(:cycle, FeatureStats::Cycles.last90)
    expect(helper.feature_node_path(area)).to include("/dashboard/features")
    expect(helper.feature_node_path(group)).to eq(feature_group_path(group.slug))
  end
end
