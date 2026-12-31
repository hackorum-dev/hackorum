class AddSessionGenerationToUsers < ActiveRecord::Migration[8.0]
  def change
    add_column :users, :session_generation, :integer, null: false, default: 0
  end
end
