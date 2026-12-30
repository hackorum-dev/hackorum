class AddListMailCheckToImapSyncStates < ActiveRecord::Migration[8.0]
  def change
    change_table :imap_sync_states, bulk: true do |t|
      t.string :list_mail_mode
      t.datetime :list_mail_log_since
      t.jsonb :list_mail_counts, null: false, default: {}
      t.bigint :junk_last_uid, null: false, default: 0
      t.integer :refused_count
      t.bigint :refused_total
      t.datetime :refused_last_at
    end
  end
end
