require "rails_helper"

RSpec.describe FeatureGroupTopic do
  it "with_area keeps memberships on areas and children only" do
    area = create(:feature_group, area: true)
    child = create(:feature_group, parent: area)
    orphan = create(:feature_group)
    on_area = create(:feature_group_topic, feature_group: area)
    on_child = create(:feature_group_topic, feature_group: child)
    create(:feature_group_topic, feature_group: orphan)
    expect(FeatureGroupTopic.with_area).to contain_exactly(on_area, on_child)
  end

  it "refuses a category node" do
    expect(build(:feature_group_topic, feature_group: create(:feature_group, category: true))).not_to be_valid
  end
end
