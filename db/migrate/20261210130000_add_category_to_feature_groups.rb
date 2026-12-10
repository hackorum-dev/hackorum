class AddCategoryToFeatureGroups < ActiveRecord::Migration[8.0]
  def change
    add_column :feature_groups, :category, :boolean, null: false, default: false
  end
end
