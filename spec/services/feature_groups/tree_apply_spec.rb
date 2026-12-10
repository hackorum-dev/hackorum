require "rails_helper"

RSpec.describe FeatureGroups::TreeApply do
  def run(kind, *entries) = described_class.apply!({ "kind" => kind, "entries" => entries })

  def thread_entry(topic, node, before: nil)
    { "topic_id" => topic.id, "before" => before, "node" => node, "rationale" => "x" }
  end

  it "rejects unknown kinds, malformed entries and unknown actions" do
    expect { described_class.apply!({ "kind" => "x", "entries" => [] }) }.to raise_error(ArgumentError)
    expect { run("areas", { "name" => "a" }) }.to raise_error(ArgumentError)
    expect { run("groups", { "name" => "a", "action" => "zap", "target" => "b" }) }.to raise_error(ArgumentError)
  end

  it "yields entries that were not applied or unchanged" do
    create(:feature_group, name: "Auth", area: true)
    create(:feature_group, name: "g", source: "llm")
    notes = []
    doc = { "kind" => "groups", "entries" => [ { "name" => "g", "action" => "parent", "target" => "Auth" },
                                               { "name" => "Foo bar", "action" => "parent", "target" => "Auth" } ] }
    expect(described_class.apply!(doc) { |*note| notes << note }).to eq(applied: 1, missing: 1)
    expect(notes).to eq([ [ :missing, "Foo bar" ] ])
    topic = create(:topic)
    create(:feature_group_topic, feature_group: FeatureGroup.find_by(name: "g"), topic:)
    notes = []
    described_class.apply!({ "kind" => "threads", "entries" => [ thread_entry(topic, "Auth", before: "x") ] }) { |*note| notes << note }
    expect(notes).to eq([ [ :stale, "topic #{topic.id}" ] ])
  end

  describe "areas" do
    it "creates a seed area, then reports unchanged" do
      expect(run("areas", { "name" => "Replication", "summary" => "s", "category" => "Cat" })).to eq(created: 1)
      cat = FeatureGroup.find_by(name: "Cat")
      expect(cat).to have_attributes(category: true, area: false, source: "seed", parent_id: nil)
      expect(FeatureGroup.find_by(name: "Replication")).to have_attributes(area: true, source: "seed", summary: "s", parent_id: cat.id)
      expect(run("areas", { "name" => "replication", "summary" => "s", "category" => "Cat" })).to eq(unchanged: 1)
    end

    it "promotes an existing group keeping its slug" do
      group = create(:feature_group, name: "Logical replication")
      parent = create(:feature_group, name: "Old", area: true)
      group.update!(parent: parent, area: false)
      expect(run("areas", { "name" => "Replication", "summary" => "s", "category" => "Cat", "promote" => "Logical replication" })).to eq(promoted: 1)
      expect(group.reload).to have_attributes(area: true, parent_id: FeatureGroup.find_by(name: "Cat").id, name: "Replication",
                                         slug: "logical-replication")
      expect(run("areas", { "name" => "Replication", "summary" => "s", "category" => "Cat", "promote" => "Logical replication" })).to eq(unchanged: 1)
    end

    it "overwrites the summary on promote" do
      group = create(:feature_group, name: "G", summary: "old")
      run("areas", { "name" => "G", "summary" => "new", "category" => "Cat", "promote" => "G" })
      expect(group.reload.summary).to eq("new")
    end

    it "is stale when the promote name was merged elsewhere" do
      src = create(:feature_group, name: "src", source: "llm")
      dst = create(:feature_group, name: "dst", source: "llm")
      src.merge_into!(dst)
      expect(run("areas", { "name" => "A", "summary" => "s", "category" => "Cat", "promote" => "src" })).to eq(stale: 1)
      expect(dst.reload.area).to be(false)
    end

    it "conflicts when the name is a plain group" do
      create(:feature_group, name: "Taken")
      expect(run("areas", { "name" => "Taken", "summary" => "s", "category" => "Cat" })).to eq(conflict: 1)
    end

    it "requires a category" do
      expect { run("areas", { "name" => "A", "summary" => "s" }) }.to raise_error(ArgumentError)
      [ nil, "", " " ].each do |blank|
        expect { run("areas", { "name" => "A", "summary" => "s", "category" => blank }) }.to raise_error(ArgumentError, /bad areas entry/)
      end
      expect(FeatureGroup.count).to eq(0)
    end

    it "puts an existing area under its category, then is unchanged, and moves it to another" do
      area = create(:feature_group, name: "Planner", area: true)
      e = { "name" => "Planner", "summary" => "s", "category" => "Query processing" }
      expect(run("areas", e)).to eq(applied: 1)
      cat = FeatureGroup.find_by(name: "Query processing")
      expect(area.reload.parent_id).to eq(cat.id)
      expect(run("areas", e)).to eq(unchanged: 1)
      expect(run("areas", e.merge("category" => "Other"))).to eq(applied: 1)
      expect(area.reload.parent).to have_attributes(name: "Other", category: true)
      expect(FeatureGroup.where(category: true).count).to eq(2)
    end

    it "reuses one category for many areas" do
      expect(run("areas", { "name" => "A", "summary" => "s", "category" => "Cat" },
                 { "name" => "B", "summary" => "s", "category" => "cat" })).to eq(created: 2)
      expect(FeatureGroup.where(category: true).count).to eq(1)
    end

    it "conflicts when the category name is not a category" do
      create(:feature_group, name: "Cat", area: true)
      expect(run("areas", { "name" => "A", "summary" => "s", "category" => "Cat" })).to eq(conflict: 1)
      expect(FeatureGroup.find_by(name: "A")).to be_nil
    end

    it "does not create the category when the area conflicts" do
      create(:feature_group, name: "Taken")
      run("areas", { "name" => "Taken", "summary" => "s", "category" => "New cat" })
      expect(FeatureGroup.find_by(name: "New cat")).to be_nil
    end

    it "leaves human areas alone unless unchanged" do
      cat = create(:feature_group, name: "Cat", category: true)
      area = create(:feature_group, name: "Planner", area: true, source: "human", parent: cat)
      expect(run("areas", { "name" => "Planner", "summary" => "s", "category" => "Cat" })).to eq(unchanged: 1)
      expect(run("areas", { "name" => "Planner", "summary" => "s", "category" => "Other" })).to eq(human: 1)
      expect(area.reload.parent_id).to eq(cat.id)
      expect(FeatureGroup.find_by(name: "Other")).to be_nil
    end

    it "does not promote a human group" do
      group = create(:feature_group, name: "G", summary: "old", source: "human")
      expect(run("areas", { "name" => "New", "summary" => "s", "category" => "Cat", "promote" => "G" })).to eq(human: 1)
      expect(group.reload).to have_attributes(area: false, name: "G", summary: "old", parent_id: nil)
      expect(FeatureGroup.find_by(name: "Cat")).to be_nil
    end

    it "conflicts when the promote target has live children" do
      group = create(:feature_group, name: "G")
      FeatureGroup.where(id: group.id).update_all(area: false)
      child = create(:feature_group, name: "C")
      FeatureGroup.where(id: child.id).update_all(parent_id: group.id)
      expect(run("areas", { "name" => "A", "summary" => "s", "category" => "Cat", "promote" => "G" })).to eq(conflict: 1)
    end
  end

  describe "groups" do
    let!(:area) { create(:feature_group, name: "Auth", area: true) }

    def entry(name, action, target, **rest) = { "name" => name, "action" => action, "target" => target }.merge(rest.stringify_keys)

    it "parents with rename and summary, then is unchanged" do
      group = create(:feature_group, name: "ldap", source: "llm")
      e = entry("ldap", "parent", "Auth", rename: "LDAP", summary: "ls")
      expect(run("groups", e)).to eq(applied: 1)
      expect(group.reload).to have_attributes(parent_id: area.id, name: "LDAP", summary: "ls")
      expect(run("groups", e)).to eq(unchanged: 1)
    end

    it "leaves human groups alone unless unchanged" do
      group = create(:feature_group, name: "ldap", summary: "mine", source: "human", parent: area)
      expect(run("groups", entry("ldap", "parent", "Auth"))).to eq(unchanged: 1)
      other = create(:feature_group, name: "Other", area: true)
      expect(run("groups", entry("ldap", "parent", "Other"), entry("ldap", "parent", "Auth", rename: "LDAP"),
                 entry("ldap", "parent", "Auth", summary: "llm"))).to eq(human: 3)
      expect(group.reload).to have_attributes(parent_id: area.id, name: "ldap", summary: "mine")
      expect(other.children).to be_empty
    end

    it "does not merge a human group" do
      group = create(:feature_group, name: "h", source: "human")
      create(:feature_group, name: "dst", source: "llm")
      expect(FeatureGroups::Versions).not_to receive(:refresh_isolated!)
      expect(run("groups", entry("h", "merge_into", "dst"))).to eq(human: 1)
      expect(group.reload.merged_into_id).to be_nil
    end

    it "refreshes versions once for all merges" do
      a = create(:feature_group, name: "a", source: "llm")
      b = create(:feature_group, name: "b", source: "llm")
      dst = create(:feature_group, name: "dst", source: "llm")
      expect(FeatureGroups::Versions).to receive(:refresh_isolated!).once.with([ a.id, dst.id, b.id ])
      expect(run("groups", entry("a", "merge_into", "dst"), entry("b", "merge_into", "dst"))).to eq(applied: 2)
    end

    it "reports missing group and target" do
      create(:feature_group, name: "g", source: "llm")
      expect(run("groups", entry("nope", "parent", "Auth"), entry("g", "parent", "nope"))).to eq(missing: 2)
    end

    it "conflicts when the target is not an area" do
      create(:feature_group, name: "g", source: "llm")
      create(:feature_group, name: "plain", source: "llm")
      expect(run("groups", entry("g", "parent", "plain"), entry("n", "create", "plain"))).to eq(conflict: 2)
    end

    it "creates a child group, then is unchanged" do
      e = entry("LDAP", "create", "Auth", summary: "s")
      expect(run("groups", e)).to eq(applied: 1)
      expect(FeatureGroup.find_by(name: "LDAP")).to have_attributes(parent_id: area.id, source: "llm")
      expect(run("groups", e)).to eq(unchanged: 1)
    end

    it "merges an llm group, moving members, and is unchanged on rerun" do
      src = create(:feature_group, name: "src", source: "llm")
      dst = create(:feature_group, name: "dst", source: "llm")
      topic = create(:topic)
      create(:feature_group_topic, feature_group: src, topic: topic)
      e = entry("src", "merge_into", "dst")
      expect(run("groups", e)).to eq(applied: 1)
      expect(src.reload.merged_into).to eq(dst)
      expect(FeatureGroupTopic.find_by(topic: topic).feature_group).to eq(dst)
      expect(run("groups", e)).to eq(unchanged: 1)
    end

    it "is stale when the named group was merged into another group" do
      src = create(:feature_group, name: "src", source: "llm")
      other = create(:feature_group, name: "other", source: "llm")
      src.merge_into!(other)
      expect(run("groups", entry("src", "merge_into", "Auth"))).to eq(stale: 1)
      expect(other.reload.merged_into_id).to be_nil
    end

    it "refuses to merge a seed group" do
      create(:feature_group, name: "s", source: "seed")
      create(:feature_group, name: "dst", source: "llm")
      expect(run("groups", entry("s", "merge_into", "dst"))).to eq(seed: 1)
    end

    it "conflicts when the target is a category" do
      create(:feature_group, name: "Cat", category: true)
      create(:feature_group, name: "g", source: "llm")
      create(:feature_group, name: "g2", source: "llm")
      expect(run("groups", entry("g", "parent", "Cat"), entry("n", "create", "Cat"), entry("g2", "merge_into", "Cat")))
        .to eq(conflict: 3)
      expect(FeatureGroup.find_by(name: "n")).to be_nil
    end

    it "conflicts on an area merging into a non-area" do
      create(:feature_group, name: "a2", area: true, source: "llm")
      create(:feature_group, name: "plain", source: "llm")
      expect(run("groups", entry("a2", "merge_into", "plain"))).to eq(conflict: 1)
    end
  end

  describe "threads" do
    let!(:area) { create(:feature_group, name: "psql", area: true) }
    let(:topic) { create(:topic) }

    it "is idempotent" do
      doc = { "kind" => "threads", "entries" => [ thread_entry(topic, "psql") ] }
      expect(described_class.apply!(doc)).to eq(applied: 1)
      expect(described_class.apply!(doc)).to eq(unchanged: 1)
      expect(WikiEdit.where(topic:, kind: "tree_apply").count).to eq(1)
      expect(WikiEdit.find_by(topic:, kind: "tree_apply")).to have_attributes(domain: "classification", endorses: false,
                                                                           diff: { "feature_group_id" => [ nil, area.id ] })
      expect(FeatureGroupTopic.find_by(topic:)).to have_attributes(feature_group: area, source: "llm", classification_run_id: nil)
    end

    it "moves an llm membership from the before node" do
      old = create(:feature_group, name: "Old")
      create(:feature_group_topic, feature_group: old, topic: topic)
      expect(run("threads", thread_entry(topic, "psql", before: "old"))).to eq(applied: 1)
      expect(FeatureGroupTopic.where(topic:).sole.feature_group).to eq(area)
    end

    it "skips human memberships and stale entries" do
      x = create(:feature_group, name: "X")
      y = create(:feature_group, name: "Y")
      human = create(:topic)
      other = create(:topic)
      create(:feature_group_topic, feature_group: x, topic: human, source: "human")
      create(:feature_group_topic, feature_group: y, topic: other, source: "llm")
      expect(run("threads", thread_entry(human, "psql", before: "X"), thread_entry(other, "psql", before: "X")))
        .to eq(human: 1, stale: 1)
      expect(FeatureGroupTopic.find_by(topic: human).feature_group).to eq(x)
      expect(FeatureGroupTopic.find_by(topic: other).feature_group).to eq(y)
    end

    it "skips a human classification state" do
      create(:classification_state, topic:, human: true)
      expect(run("threads", thread_entry(topic, "psql"))).to eq(human: 1)
      expect(FeatureGroupTopic.find_by(topic:)).to be_nil
    end

    it "logs a tree_apply row without notification" do
      expect(Wiki::Notifier).not_to receive(:call)
      expect { run("threads", thread_entry(topic, "psql")) }.to change { WikiEdit.where(kind: "tree_apply").count }.by(1)
    end

    it "refreshes versions once for all moved threads" do
      old = create(:feature_group, name: "Old")
      other = create(:topic)
      create(:feature_group_topic, feature_group: old, topic: topic)
      expect(FeatureGroups::Versions).to receive(:refresh_isolated!).once.with([ old.id, area.id ])
      expect(run("threads", thread_entry(topic, "psql", before: "Old"), thread_entry(other, "psql"))).to eq(applied: 2)
    end

    it "conflicts when the node is a category" do
      create(:feature_group, name: "Cat", category: true)
      expect(run("threads", thread_entry(topic, "Cat"))).to eq(conflict: 1)
      expect(FeatureGroupTopic.find_by(topic:)).to be_nil
    end

    it "reports missing topic and node" do
      expect(run("threads", thread_entry(topic, "nope"), { "topic_id" => 0, "before" => nil, "node" => "psql", "rationale" => "x" }))
        .to eq(missing: 2)
    end
  end
end
