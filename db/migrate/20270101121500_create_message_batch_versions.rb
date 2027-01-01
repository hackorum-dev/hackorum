class CreateMessageBatchVersions < ActiveRecord::Migration[8.0]
  def change
    create_table :message_batch_versions, id: false do |t|
      t.bigint :topic_id, primary_key: true
      t.string :token, null: false
    end
    add_foreign_key :message_batch_versions, :topics, on_delete: :cascade
  end
end
