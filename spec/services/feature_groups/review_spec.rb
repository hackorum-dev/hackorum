require "rails_helper"

RSpec.describe FeatureGroups::Review do
  let(:user) { create(:user) }
  let(:review) { described_class.new(user: user) }
  let!(:category) { create(:feature_group, name: "Replication", category: true) }
  let!(:area) { create(:feature_group, name: "Logical", area: true, parent: category) }
  let!(:feature) { create(:feature_group, name: "Slots", parent: area) }

  it "anyone creates a feature under an area" do
    group = review.create!(name: "  Failover   slots ", level: "feature", parent: area, summary: "sync")
    expect(group).to have_attributes(name: "Failover slots", source: "human", parent_id: area.id, summary: "sync", human: true)
    expect(group).not_to be_area
    expect(WikiEdit.where(domain: "tree", kind: "create").sole).to have_attributes(
      user_id: user.id, feature_group_id: group.id,
      diff: { "name" => "Failover slots", "level" => "feature", "parent_id" => area.id })
  end

  it "creates categories and areas" do
    cat = review.create!(name: "Storage", level: "category")
    expect(cat).to be_category
    expect(review.create!(name: "Heap", level: "area", parent: cat)).to be_area
  end

  it "refuses bad create input" do
    expect { review.create!(name: "x", level: "area") }.to raise_error(described_class::Invalid)
    expect { review.create!(name: "x", level: "feature", parent: category) }.to raise_error(described_class::Invalid)
    expect { review.create!(name: "x", level: "feature") }.to raise_error(described_class::Invalid)
    expect { review.create!(name: " ", level: "feature", parent: area) }.to raise_error(described_class::Invalid, /name/)
    expect { review.create!(name: "x", level: "bogus", parent: area) }.to raise_error(described_class::Invalid)
    expect { review.create!(name: "logical", level: "area", parent: category) }.to raise_error(described_class::Invalid, /already exists/)
  end

  it "rename clash is refused" do
    create(:feature_group, name: "Other", parent: area)
    expect { review.update!(feature, lock_version: feature.lock_version, name: " other ") }
      .to raise_error(described_class::Invalid, /already exists/)
  end

  it "logs rename and summary rows and marks human" do
    edits = review.update!(feature, lock_version: feature.lock_version, name: "Slot sync", summary: "about slots")
    expect(edits.map(&:kind)).to contain_exactly("rename", "summary")
    expect(edits.find { |e| e.kind == "rename" }.diff).to eq("name" => [ "Slots", "Slot sync" ])
    expect(feature.reload).to have_attributes(name: "Slot sync", source: "human", human: true)
  end

  it "slug unchanged after rename" do
    slug = feature.slug
    review.update!(feature, lock_version: feature.lock_version, name: "Totally new")
    expect(feature.reload.slug).to eq(slug)
  end

  it "no change is an agree" do
    edits = review.update!(feature, lock_version: feature.lock_version, name: "Slots")
    expect(edits.map(&:kind)).to eq([ "agree" ])
    expect(feature.reload.endorsement_count).to eq(1)
  end

  it "refuses a second agree" do
    review.agree!(feature, lock_version: feature.lock_version)
    expect { review.agree!(feature.reload, lock_version: feature.lock_version) }.to raise_error(described_class::Invalid)
  end

  it "refuses stale lock versions" do
    expect { review.update!(feature, lock_version: feature.lock_version + 1, name: "Z") }.to raise_error(described_class::Stale)
    expect { review.agree!(feature, lock_version: 99) }.to raise_error(described_class::Stale)
  end

  it "area with children can not become a feature" do
    expect { review.update!(area, lock_version: area.lock_version, level: "feature", parent: create(:feature_group, area: true, parent: category)) }
      .to raise_error(described_class::Invalid, /children/)
  end

  it "area without children becomes a feature" do
    other = create(:feature_group, name: "Other area", area: true, parent: category)
    empty = create(:feature_group, name: "Empty", area: true, parent: category)
    review.update!(empty, lock_version: empty.lock_version, level: "feature", parent: other)
    expect(empty.reload).to have_attributes(area: false, parent_id: other.id)
  end

  it "feature becomes an area under a category" do
    review.update!(feature, lock_version: feature.lock_version, level: "area", parent: category)
    expect(feature.reload).to have_attributes(area: true, parent_id: category.id)
  end

  it "feature can not move under a category" do
    expect { review.update!(feature, lock_version: feature.lock_version, parent: category) }
      .to raise_error(described_class::Invalid, /area/)
  end

  it "category can not change level or parent" do
    expect { review.update!(category, lock_version: category.lock_version, level: "area", parent: category) }
      .to raise_error(described_class::Invalid, /category/)
    expect { review.update!(area, lock_version: area.lock_version, level: "category") }
      .to raise_error(described_class::Invalid, /category/)
  end

  it "node can not move under its own child" do
    expect { review.update!(area, lock_version: area.lock_version, parent: feature) }
      .to raise_error(described_class::Invalid, /itself|child|under/)
    expect { review.update!(feature, lock_version: feature.lock_version, parent: feature) }
      .to raise_error(described_class::Invalid, /itself|child|under/)
  end

  it "move logs parent and level" do
    other = create(:feature_group, name: "Physical", area: true, parent: category)
    edits = review.update!(feature, lock_version: feature.lock_version, parent: other)
    expect(edits.sole).to have_attributes(kind: "move", diff: { "parent_id" => [ area.id, other.id ], "level" => [ "feature", "feature" ] })
    expect(feature.reload.parent_id).to eq(other.id)
  end

  it "revert of rename restores the name" do
    edit = review.update!(feature, lock_version: feature.lock_version, name: "Renamed").sole
    reverted = review.revert!(edit, lock_version: feature.reload.lock_version)
    expect(feature.reload.name).to eq("Slots")
    expect(reverted.sole).to have_attributes(kind: "rename", reverted_edit_id: edit.id)
  end

  it "revert of move restores parent and level" do
    other = create(:feature_group, name: "Physical", area: true, parent: category)
    edit = review.update!(feature, lock_version: feature.lock_version, parent: other).sole
    review.revert!(edit, lock_version: feature.reload.lock_version)
    expect(feature.reload.parent_id).to eq(area.id)
  end

  it "refuses to revert a foreign or agree row" do
    agree = review.agree!(feature, lock_version: feature.lock_version)
    expect { review.revert!(agree, lock_version: feature.reload.lock_version) }.to raise_error(described_class::Invalid)
  end

  it "refuses edits of merged nodes" do
    feature.merge_into!(create(:feature_group, name: "Target", parent: area))
    expect { review.update!(feature.reload, lock_version: feature.lock_version, name: "x") }.to raise_error(described_class::Invalid)
  end
end
