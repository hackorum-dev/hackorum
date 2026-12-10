class AddTreeToFeatureGroups < ActiveRecord::Migration[8.0]
  def change
    add_reference :feature_groups, :parent, foreign_key: { to_table: :feature_groups }, index: true
    add_column :feature_groups, :area, :boolean, null: false, default: false
  end
end
