class CreateFeatureThreadCycles < ActiveRecord::Migration[8.0]
  def change
    create_table :feature_thread_cycles do |t|
      t.bigint :topic_id, null: false
      t.string :cycle, null: false
      t.integer :messages, null: false, default: 0
      t.integer :people, null: false, default: 0
      t.integer :committer_messages, null: false, default: 0
      t.integer :patch_messages, null: false, default: 0
      t.integer :commits, null: false, default: 0
      t.boolean :started_in_cycle, null: false, default: false
      t.datetime :first_message_at
      t.datetime :last_message_at
      t.string :commitfest_status
      t.datetime :refreshed_at, null: false
      t.index [ :cycle, :topic_id ], unique: true
      t.index :topic_id
    end

    create_table :feature_thread_cycle_people do |t|
      t.bigint :topic_id, null: false
      t.string :cycle, null: false
      t.bigint :person_id, null: false
      t.integer :messages, null: false, default: 0
      t.boolean :committer, null: false, default: false
      t.index [ :cycle, :topic_id, :person_id ], unique: true, name: "index_feature_cycle_people_unique"
      t.index [ :cycle, :person_id ]
    end
  end
end
