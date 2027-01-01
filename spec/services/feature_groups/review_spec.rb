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

  it "admins create categories, anyone creates areas" do
    expect { review.create!(name: "Storage", level: "category") }.to raise_error(described_class::Invalid, /admins/)
    cat = described_class.new(user: create(:user, admin: true)).create!(name: "Storage", level: "category")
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

  describe "limits" do
    let(:admin_review) { described_class.new(user: create(:user, admin: true)) }

    def update(node, by: review, **attrs)
      by.update!(node, lock_version: node.reload.lock_version, **attrs)
    end

    it "names have 80 characters, summaries 500" do
      made = review.create!(name: "n" * 80, level: "feature", parent: area, summary: "s" * 500)
      expect { review.create!(name: "n" * 81, level: "feature", parent: area) }.to raise_error(described_class::Invalid, /name is longer than 80/)
      expect { review.create!(name: "x", level: "feature", parent: area, summary: "s" * 501) }
        .to raise_error(described_class::Invalid, /summary is longer than 500/)
      expect { update(made, name: "m" * 81) }.to raise_error(described_class::Invalid, /80/)
      expect { update(made, summary: "t" * 501) }.to raise_error(described_class::Invalid, /500/)
    end

    it "makes one line of a text and refuses other control characters" do
      update(feature, summary: " two \r\n lines\t here ")
      expect(feature.reload.summary).to eq("two lines here")
      expect { update(feature, summary: "a\u202Eb") }.to raise_error(described_class::Invalid, /control or format/)
      expect { update(feature, name: "a\u200Bb") }.to raise_error(described_class::Invalid, /control or format/)
    end

    it "does not check what stays, but what a revert brings back" do
      feature.update_columns(name: "n" * 100, summary: "s" * 600)
      update(feature, name: "n" * 100, summary: "short")
      edit = WikiEdit.find_by!(kind: "summary")
      update(feature, name: "Slots")
      expect { review.revert!(edit, lock_version: feature.reload.lock_version) }.to raise_error(described_class::Invalid, /500/)
      rename = WikiEdit.find_by!(kind: "rename")
      expect { review.revert!(rename, lock_version: feature.reload.lock_version) }.to raise_error(described_class::Invalid, /80/)
    end

    it "only admins change a category, everybody agrees with it" do
      edit = update(category, by: admin_review, name: "Replicas", summary: "all of it").first
      expect { update(category, name: "Mine") }.to raise_error(described_class::Invalid, described_class::ADMIN_ONLY)
      expect { update(category, summary: "mine") }.to raise_error(described_class::Invalid, described_class::ADMIN_ONLY)
      expect { review.revert!(edit, lock_version: category.reload.lock_version) }.to raise_error(described_class::Invalid, described_class::ADMIN_ONLY)
      expect(review.agree!(category, lock_version: category.reload.lock_version).kind).to eq("agree")
      admin_review.revert!(edit, lock_version: category.reload.lock_version)
      expect(category.reload.name).to eq("Replication")
    end

    it "stops new nodes at the daily limit, not for admins" do
      stub_const("Wiki::Limits::NODES", 1)
      review.create!(name: "One", level: "feature", parent: area)
      expect { review.create!(name: "Two", level: "feature", parent: area) }.to raise_error(described_class::Invalid, /new areas and features/)
      2.times { |i| admin_review.create!(name: "Admin #{i}", level: "feature", parent: area) }
      update(feature, name: "Still editable")
      expect(feature.reload.name).to eq("Still editable")
    end

    it "never gives the address of the form" do
      expect(review.create!(name: "New", level: "feature", parent: area)).to have_attributes(name: "New", slug: "new-2")
    end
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
