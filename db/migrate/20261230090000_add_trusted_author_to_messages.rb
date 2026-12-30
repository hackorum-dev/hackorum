class AddTrustedAuthorToMessages < ActiveRecord::Migration[8.0]
  def change
    add_column :messages, :trusted_author, :boolean, null: false, default: true
  end
end
