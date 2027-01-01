class CreateMailEchoReports < ActiveRecord::Migration[8.0]
  def change
    create_table :mail_echo_reports do |t|
      t.bigint :message_id, null: false
      t.bigint :candidate_id, null: false
      t.string :reason, null: false
      t.datetime :created_at, null: false
      t.index [ :message_id, :candidate_id ], unique: true
    end

    create_table :mail_echo_acknowledgements do |t|
      t.bigint :message_id, null: false, index: { unique: true }
      t.bigint :admin_id, null: false
      t.datetime :created_at, null: false
    end

    add_index :messages, :id, where: "state = 'pending'", name: "index_messages_pending"
  end
end
