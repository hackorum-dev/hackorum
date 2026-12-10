require "rails_helper"

RSpec.describe FeatureGroup do
  it "normalizes names" do
    expect(FeatureGroup.normalize_name("  SQL/PGQ  ")).to eq(FeatureGroup.normalize_name("sql/pgq"))
    expect(FeatureGroup.normalize_name("FOR  PORTION OF")).to eq("for portion of")
  end

  it "builds unique slugs" do
    expect(create(:feature_group, name: "SQL/PGQ").slug).to eq("sql-pgq")
    expect(create(:feature_group, name: "SQL PGQ").slug).to eq("sql-pgq-2")
  end

  it "merges members and follows merge chains" do
    a, b, c = create_list(:feature_group, 3)
    t = create(:feature_group_topic, feature_group: a)
    a.merge_into!(b)
    b.merge_into!(c)
    expect(t.reload.feature_group).to eq(c)
    expect(a.reload.surviving).to eq(c)
    expect(FeatureGroup.find_by_normalized_name(a.name)).to eq(c)
  end

  it "prefers a live group over a merged one with the same name" do
    live = create(:feature_group, name: "REPACK")
    gone = create(:feature_group, name: "repack ")
    gone.merge_into!(create(:feature_group))
    expect(FeatureGroup.find_by_normalized_name("Repack")).to eq(live)
  end

  it "finds live groups by normalized name" do
    g = create(:feature_group, name: "FOR PORTION OF")
    expect(FeatureGroup.find_by_normalized_name(" for  portion of ")).to eq(g)
  end

  it "reports human membership" do
    expect(build(:feature_group_topic, source: "human")).to be_human
    expect(build(:feature_group_topic)).not_to be_human
  end

  it "logs group_merge for every moved thread and a tree merge row on both nodes" do
    a, b = create_list(:feature_group, 2)
    seeded = create(:bug_state)
    classified = create(:classification_state)
    plain = create(:topic)
    [ seeded.topic, classified.topic, plain ].each { |t| create(:feature_group_topic, feature_group: a, topic: t) }
    a.merge_into!(b)
    rows = WikiEdit.where(kind: "group_merge")
    expect(rows.pluck(:topic_id)).to contain_exactly(seeded.topic_id, classified.topic_id, plain.id)
    expect(rows.pluck(:domain).uniq).to eq([ "classification" ])
    expect(rows.find_by(topic_id: plain.id)).to have_attributes(user_id: nil, diff: { "feature_group_id" => [ a.id, b.id ] })
    expect(WikiEdit.where(domain: "tree", kind: "merge").pluck(:feature_group_id)).to contain_exactly(a.id, b.id)
    expect(WikiEdit.where(kind: "merge")).to all(have_attributes(user_id: nil, endorses: false))
  end

  describe "tree" do
    let(:area) { create(:feature_group, name: "Planner", area: true) }

    it "accepts a child of a live area" do
      expect(build(:feature_group, parent: area)).to be_valid
    end

    it "refuses a parent that is not an area, an area with a parent, and a merged parent" do
      child = create(:feature_group, parent: area)
      expect(build(:feature_group, parent: child)).not_to be_valid
      expect(build(:feature_group, area: true, parent: area)).not_to be_valid
      gone = create(:feature_group, area: true)
      gone.update_columns(merged_into_id: area.id)
      expect(build(:feature_group, parent: gone)).not_to be_valid
    end

    it "refuses to un-area an area that has live children" do
      create(:feature_group, parent: area)
      area.area = false
      expect(area).not_to be_valid
    end

    it "names, rolls up and finds the area" do
      child = create(:feature_group, name: "Skip scan", parent: area)
      orphan = create(:feature_group)
      expect(child.display_name).to eq("Planner \u203a Skip scan")
      expect(child.display_name(" > ")).to eq("Planner > Skip scan")
      expect(area.display_name).to eq("Planner")
      expect(child.area_node).to eq(area)
      expect(area.area_node).to eq(area)
      expect(orphan.area_node).to be_nil
      expect(area.subtree_ids).to contain_exactly(area.id, child.id)
      expect(child.subtree_ids).to eq([ child.id ])
      expect(FeatureGroup.areas).to eq([ area ])
    end

    it "merges an area into an area with its children" do
      other = create(:feature_group, area: true)
      child = create(:feature_group, parent: area)
      area.merge_into!(other)
      expect(child.reload.parent_id).to eq(other.id)
    end

    it "refuses to merge an area into a child group" do
      child = create(:feature_group, parent: create(:feature_group, area: true))
      expect { area.merge_into!(child) }.to raise_error(ArgumentError, /area/)
    end

    it "dissolves a child into its area by merging" do
      child = create(:feature_group, parent: area)
      t = create(:feature_group_topic, feature_group: child)
      child.merge_into!(area)
      expect(t.reload.feature_group_id).to eq(area.id)
    end
  end

  describe "categories" do
    let(:cat) { create(:feature_group, name: "Query processing", category: true) }
    let(:area) { create(:feature_group, name: "Planner", area: true, parent: cat) }

    it "puts areas under a live category and groups under a live area" do
      expect(area).to be_valid
      child = create(:feature_group, parent: area)
      expect(build(:feature_group, parent: cat)).not_to be_valid
      expect(build(:feature_group, area: true, parent: child)).not_to be_valid
      expect(build(:feature_group, area: true, parent: create(:feature_group, area: true))).not_to be_valid
      gone = create(:feature_group, category: true)
      gone.update_columns(merged_into_id: cat.id)
      expect(build(:feature_group, area: true, parent: gone)).not_to be_valid
    end

    it "keeps a category parentless and not an area" do
      expect(build(:feature_group, category: true, area: true)).not_to be_valid
      expect(build(:feature_group, category: true, parent: create(:feature_group, category: true))).not_to be_valid
    end

    it "refuses to make a group with threads a category" do
      group = create(:feature_group)
      create(:feature_group_topic, feature_group: group)
      group.category = true
      expect(group).not_to be_valid
      expect(group.errors[:category]).to include("cannot hold threads")
    end

    it "refuses to un-category a category that has live areas" do
      area
      cat.category = false
      expect(cat).not_to be_valid
    end

    it "finds, rolls up and names" do
      child = create(:feature_group, name: "Skip scan", parent: area)
      orphan = create(:feature_group)
      expect(FeatureGroup.categories).to eq([ cat ])
      expect(FeatureGroup.areas).to eq([ area ])
      expect(cat).to be_category
      expect([ cat, area, child, orphan ].map(&:category_node)).to eq([ cat, cat, cat, nil ])
      expect(cat.area_node).to be_nil
      expect(cat.subtree_ids).to contain_exactly(cat.id, area.id, child.id)
      expect(area.subtree_ids).to contain_exactly(area.id, child.id)
      expect(child.display_name).to eq("Planner › Skip scan")
      expect(area.display_name).to eq("Planner")
    end

    it "computes the category id in SQL" do
      child = create(:feature_group, parent: area)
      sql = "SELECT a.id, #{FeatureGroup.category_id_sql('a')} FROM feature_groups a WHERE a.id IN (#{[ cat.id, area.id, child.id ].join(',')})"
      rows = ActiveRecord::Base.connection.select_rows(sql).to_h
      expect(rows).to eq(cat.id => cat.id, area.id => cat.id, child.id => nil)
    end

    it "merges a category into a category with its areas" do
      other = create(:feature_group, category: true)
      area
      cat.merge_into!(other)
      expect(area.reload.parent_id).to eq(other.id)
    end

    it "refuses other merges involving a category" do
      expect { cat.merge_into!(area) }.to raise_error(ArgumentError, /category/)
      expect { area.merge_into!(cat) }.to raise_error(ArgumentError, /category/)
      expect { create(:feature_group).merge_into!(cat) }.to raise_error(ArgumentError, /category/)
    end
  end
end
