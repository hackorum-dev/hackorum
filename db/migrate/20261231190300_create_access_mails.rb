class CreateAccessMails < ActiveRecord::Migration[8.0]
  def change
    create_table :access_mails do |t|
      t.string :recipient, null: false
      t.string :subject, null: false
      t.text :body, null: false
      t.datetime :created_at, null: false
    end

    change_table :users, bulk: true do |t|
      t.datetime :address_change_times, array: true, null: false, default: []
      t.datetime :token_change_times, array: true, null: false, default: []
    end
  end
end
