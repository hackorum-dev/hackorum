class TrackImapAttempts < ActiveRecord::Migration[8.0]
  def change
    add_column :imap_sync_states, :sources, :jsonb, null: false, default: {}
    create_table :imap_attempts do |t|
      t.references :imap_sync_state, null: false, foreign_key: { on_delete: :cascade }
      t.string :receiver, :folder, :stage, null: false
      t.bigint :uidvalidity, :uid, null: false
      t.integer :attempts, default: 0, null: false
      t.string :reason
      t.bigint :expected_list_id
      t.datetime :failed_at, :acknowledged_at
      t.timestamps
      t.index %i[receiver folder uidvalidity uid], unique: true
      t.index :failed_at
    end
  end
end
