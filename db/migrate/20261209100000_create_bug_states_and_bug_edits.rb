class CreateBugStatesAndBugEdits < ActiveRecord::Migration[8.0]
  def change
    create_table :bug_states do |t|
      t.references :topic, null: false, foreign_key: true, index: { unique: true }
      t.references :triage_run, foreign_key: { on_delete: :nullify }
      t.string :verdict, null: false
      t.string :impact
      t.string :effect
      t.string :affected_versions, array: true, null: false, default: []
      t.boolean :human, null: false, default: false
      t.boolean :llm_differs, null: false, default: false
      t.datetime :edited_at
      t.datetime :reviewed_at
      t.integer :endorsement_count, null: false, default: 0
      t.integer :lock_version, null: false, default: 0
      t.timestamps
    end
    add_index :bug_states, :verdict
    add_index :bug_states, [ :human, :endorsement_count ]
    add_index :bug_states, :affected_versions, using: :gin

    create_table :bug_edits do |t|
      t.references :topic, null: false, foreign_key: true, index: false
      t.references :user, foreign_key: true
      t.string :kind, null: false
      t.jsonb :diff, null: false, default: {}
      t.boolean :endorses, null: false, default: true
      t.bigint :reverted_edit_id
      t.timestamps
    end
    add_index :bug_edits, [ :topic_id, :id ]
    add_index :bug_edits, :created_at
  end
end
