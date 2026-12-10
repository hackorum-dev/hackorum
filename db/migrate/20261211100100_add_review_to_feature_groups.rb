class AddReviewToFeatureGroups < ActiveRecord::Migration[8.0]
  def change
    add_column :feature_groups, :human, :boolean, default: false, null: false
    add_column :feature_groups, :edited_at, :datetime
    add_column :feature_groups, :reviewed_at, :datetime
    add_column :feature_groups, :endorsement_count, :integer, default: 0, null: false
    add_column :feature_groups, :lock_version, :integer, default: 0, null: false
  end
end
