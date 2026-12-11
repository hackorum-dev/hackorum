require "rails_helper"

RSpec.describe "Search group: selector", type: :service do
  let(:parser) { Search::QueryParser.new }
  let(:user) { create(:user) }

  def build_query(query_string)
    ast = parser.parse(query_string)
    validated = Search::QueryValidator.new(ast).validate
    Search::QueryBuilder.new(ast: validated.ast, user: user).build
  end

  def ids(query)
    build_query(query).relation.pluck(:id)
  end

  let!(:group) { create(:feature_group, name: "Incremental Backup") }
  let!(:grouped) { create(:topic) }
  let!(:orphan_row) { create(:topic) }
  let!(:ungrouped) { create(:topic) }

  before do
    create(:feature_group_topic, feature_group: group, topic: grouped)
    create(:feature_group_topic, feature_group: nil, topic: orphan_row)
  end

  it "finds by slug" do
    expect(ids("group:#{group.slug}")).to contain_exactly(grouped.id)
  end

  it "area includes child group threads" do
    area = create(:feature_group, name: "Backup area", area: true)
    child = create(:feature_group, name: "Child", parent: area)
    kid_topic = create(:topic)
    create(:feature_group_topic, feature_group: child, topic: kid_topic)
    expect(ids("group:#{area.slug}")).to contain_exactly(kid_topic.id)
    expect(ids("group:#{child.slug}")).to contain_exactly(kid_topic.id)
    expect(ids("group:#{group.slug}")).to contain_exactly(grouped.id)
  end

  it "category includes its areas and their groups" do
    cat = create(:feature_group, name: "Replication and backup", category: true)
    area = create(:feature_group, name: "Backup area", area: true, parent: cat)
    child = create(:feature_group, name: "Child", parent: area)
    area_topic = create(:topic)
    kid_topic = create(:topic)
    create(:feature_group_topic, feature_group: area, topic: area_topic)
    create(:feature_group_topic, feature_group: child, topic: kid_topic)
    expect(ids("group:#{cat.slug}")).to contain_exactly(area_topic.id, kid_topic.id)
  end

  it "finds by name in other case" do
    expect(ids('group:"incremental BACKUP"')).to contain_exactly(grouped.id)
  end

  it "resolves a merged group to the survivor" do
    old = create(:feature_group, name: "Old name")
    old.merge_into!(group)
    expect(ids("group:#{old.slug}")).to contain_exactly(grouped.id)
  end

  it "unknown group matches nothing with a warning, negated everything" do
    result = build_query("group:nonexistent")
    expect(result.relation.pluck(:id)).to be_empty
    expect(result.warnings.join).to include("Unknown group 'nonexistent'")
    expect(ids("-group:nonexistent")).to include(grouped.id, orphan_row.id, ungrouped.id)
  end

  it "has:group excludes null-group rows and ungrouped topics, -has:group includes them", :aggregate_failures do
    result = ids("has:group")
    expect(result).to contain_exactly(grouped.id)

    expect(ids("-has:group")).to include(orphan_row.id, ungrouped.id)
  end
end
