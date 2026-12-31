class AddWrongPasswordTimesToUsers < ActiveRecord::Migration[8.0]
  def change
    add_column :users, :wrong_password_times, :datetime, array: true, null: false, default: []
  end
end
