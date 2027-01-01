class CreateOutgoingAttempts < ActiveRecord::Migration[8.0]
  def up
    create_table :outgoing_attempts do |t|
      t.string :rfc_message_id, null: false, index: { using: :hash }
      t.bigint :draft_id, index: true
      t.string :send_digest
      t.datetime :submitted_at, index: true
      t.bigint :parent_id
      t.string :in_reply_to
      t.string :sender
      t.jsonb :recipients
      t.jsonb :content
      t.boolean :override
      t.datetime :accepted_at
      t.bigint :identity_id
      t.datetime :returned_at
      t.bigint :message_id, index: true
    end

    execute <<~SQL
      INSERT INTO outgoing_attempts (rfc_message_id, draft_id)
      SELECT trim(both '<>' from rfc_message_id), id FROM outgoing_drafts
      WHERE rfc_message_id IS NOT NULL AND rfc_message_id <> ''
    SQL
    execute <<~SQL
      UPDATE outgoing_drafts
      SET status = 'idle', sending_started_at = NULL,
          last_send_error = 'The mail may have gone out, check the list before sending again.'
      WHERE status IN ('idle', 'sending') AND rfc_message_id IS NOT NULL AND rfc_message_id <> ''
    SQL
  end

  def down
    drop_table :outgoing_attempts
  end
end
