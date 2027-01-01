require "rails_helper"

RSpec.describe "Feature group reviews", type: :request do
  let(:category) { create(:feature_group, name: "Replication", category: true) }
  let(:area) { create(:feature_group, name: "Logical", area: true, parent: category) }
  let(:feature) { create(:feature_group, name: "Slots", parent: area) }
  let(:user) { create(:user) }
  let(:frame) { { "Turbo-Frame" => "feature-group-edit-modal" } }

  it "guest gets 401 on update" do
    patch feature_group_review_path(feature.slug), params: { lock_version: feature.lock_version, name: "x" }
    expect(response).to have_http_status(:unauthorized)
  end

  context "signed in" do
    before { sign_in_as(user) }

    it "renames and redirects to the page" do
      patch feature_group_review_path(feature.slug), params: { lock_version: feature.lock_version, name: "Slot sync", summary: "s", level: "feature", parent_id: area.id }
      expect(response).to redirect_to(feature_group_path(feature.slug))
      expect(feature.reload).to have_attributes(name: "Slot sync", summary: "s")
    end

    it "keeps the summary when none is sent" do
      feature.update!(summary: "keep me")
      patch feature_group_review_path(feature.slug), params: { lock_version: feature.lock_version, name: "Slot sync", level: "feature", parent_id: area.id }
      expect(feature.reload).to have_attributes(name: "Slot sync", summary: "keep me")
    end

    it "invalid move shows the message in the dialog" do
      patch feature_group_review_path(feature.slug), params: { lock_version: feature.lock_version, name: "Mine", level: "feature", parent_id: category.id }, headers: frame
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("needs an area")
      expect(response.body).to include("Mine")
      expect(feature.reload.name).to eq("Slots")
    end

    it "stale submit renders the dialog" do
      patch feature_group_review_path(feature.slug), params: { lock_version: feature.lock_version + 5, name: "Mine" }, headers: frame
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("changed")
    end

    it "agrees" do
      post agree_feature_group_review_path(feature.slug), params: { lock_version: feature.lock_version }
      expect(response).to redirect_to(feature_group_path(feature.slug))
      expect(WikiEdit.where(domain: "tree", kind: "agree", feature_group_id: feature.id).count).to eq(1)
    end

    it "reverts" do
      edit = FeatureGroups::Review.new(user: user).update!(feature, lock_version: feature.lock_version, name: "New").sole
      post revert_feature_group_review_path(feature.slug), params: { lock_version: feature.reload.lock_version, edit_id: edit.id }
      expect(feature.reload.name).to eq("Slots")
    end

    it "has no form fields for a category, except for admins" do
      get edit_feature_group_review_path(category.slug), headers: frame
      expect(response.body).to include("Only admins can create or change a category", "Agree")
      expect(response.body).not_to include(">Save<")
      user.update!(admin: true)
      get edit_feature_group_review_path(category.slug), headers: frame
      expect(response.body).to include(">Save<")
      expect(response.body).not_to include("Only admins can")
    end

    it "names the limit for too many changes" do
      stub_const("Wiki::Limits::EDITS", 0)
      patch feature_group_review_path(feature.slug), params: { lock_version: feature.lock_version, name: "Mine" }, headers: frame
      expect(response.body).to include("limit of 0 changes")
      post feature_groups_path, params: { name: "Failover", level: "feature", parent_id: area.id }, headers: frame
      expect(response.body).to include("limit of 0 changes")
      expect([ feature.reload.name, FeatureGroup.where(name: "Failover").count ]).to eq([ "Slots", 0 ])
    end

    it "creates a node" do
      post feature_groups_path, params: { name: "Failover", level: "feature", parent_id: area.id }
      created = FeatureGroup.find_by!(name: "Failover")
      expect(response).to redirect_to(feature_group_path(created.slug))
    end

    it "shows a create clash in the dialog" do
      feature
      post feature_groups_path, params: { name: "slots", level: "feature", parent_id: area.id }, headers: { "Turbo-Frame" => "feature-group-edit-modal" }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("already exists")
    end
  end

  it "shows the edit button to signed in users only" do
    get feature_group_path(feature.slug)
    expect(response.body).not_to include("Edit")
    sign_in_as(create(:user))
    get feature_group_path(feature.slug)
    expect(response.body).to include(edit_feature_group_review_path(feature.slug))
  end
end
