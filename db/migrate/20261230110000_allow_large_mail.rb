class AllowLargeMail < ActiveRecord::Migration[8.0]
  def up
    enable_extension "pgcrypto"
    remove_index :messages, name: "index_messages_on_message_id"
    remove_index :messages, name: "index_messages_on_orphan_reply_to_message_id"
    add_index :messages, "digest(message_id, 'sha256')", unique: true, name: "unique_message_digest"
    add_index :messages, :message_id, using: :hash
    add_index :messages, :reply_to_message_id, using: :hash, where: "reply_to_id IS NULL AND reply_to_message_id IS NOT NULL",
      name: "index_messages_on_orphan_reply_to_message_id"

    remove_column :messages, :body_tsv
    add_column :messages, :body_search_length, :integer
    execute <<~SQL
      ALTER TABLE messages ADD COLUMN body_tsv tsvector GENERATED ALWAYS AS
        (to_tsvector('english', coalesce(substring(body FROM 1 FOR body_search_length), body, ''))) STORED
    SQL
    add_index :messages, :body_tsv, using: :gin
  end
end
