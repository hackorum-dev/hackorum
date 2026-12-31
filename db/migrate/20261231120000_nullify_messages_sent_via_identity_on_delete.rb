class NullifyMessagesSentViaIdentityOnDelete < ActiveRecord::Migration[8.0]
  disable_ddl_transaction!

  INDEX_NAME = :index_messages_on_sent_via_identity_id

  def up
    remove_index :messages, name: INDEX_NAME, algorithm: :concurrently, if_exists: true
    add_index :messages, :sent_via_identity_id,
              name: INDEX_NAME,
              where: "sent_via_identity_id IS NOT NULL",
              algorithm: :concurrently

    transaction do
      remove_foreign_key :messages, :identities, column: :sent_via_identity_id
      add_foreign_key :messages, :identities, column: :sent_via_identity_id,
                      on_delete: :nullify, validate: false
    end
    validate_foreign_key :messages, :identities, column: :sent_via_identity_id
  end

  def down
    transaction do
      remove_foreign_key :messages, :identities, column: :sent_via_identity_id
      add_foreign_key :messages, :identities, column: :sent_via_identity_id, validate: false
    end
    validate_foreign_key :messages, :identities, column: :sent_via_identity_id
    remove_index :messages, name: INDEX_NAME, algorithm: :concurrently, if_exists: true
  end
end
