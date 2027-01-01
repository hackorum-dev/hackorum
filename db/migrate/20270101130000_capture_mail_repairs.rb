class CaptureMailRepairs < ActiveRecord::Migration[8.0]
  def up
    create_table :mail_repairs, id: false do |t|
      t.bigint :message_id, primary_key: true
      t.string :outcome
      t.timestamps
    end
    create_table :mail_repair_events do |t|
      t.bigint :message_id, null: false, index: true
      t.string :action, null: false
      t.string :reason
      t.string :approval
      t.datetime :created_at, null: false
    end
    create_table :mail_rebuilds, id: false do |t|
      t.integer :id, primary_key: true
      t.datetime :completed_at
    end
    execute <<~SQL
      INSERT INTO mail_repairs (message_id, created_at, updated_at)
      SELECT id, NOW(), NOW() FROM messages
      WHERE state = 'sent' AND (sent_at IS NOT NULL OR sent_via_identity_id IS NOT NULL)
    SQL
    execute <<~SQL
      INSERT INTO mail_rebuilds (id, completed_at)
      VALUES (1, CASE WHEN NOT EXISTS (SELECT FROM mail_repairs) THEN NOW() END)
    SQL
  end

  def down
    drop_table :mail_rebuilds
    drop_table :mail_repair_events
    drop_table :mail_repairs
  end
end
