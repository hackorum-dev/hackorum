class CreateClassificationStates < ActiveRecord::Migration[8.0]
  def change
    create_table :classification_states do |t|
      t.references :topic, null: false, foreign_key: true, index: { unique: true }
      t.references :classification_run, foreign_key: { on_delete: :nullify }
      t.string :kind, null: false
      t.string :size
      t.boolean :enhancement
      t.boolean :not_a_bug, null: false, default: false
      t.boolean :human, null: false, default: false
      t.boolean :llm_differs, null: false, default: false
      t.datetime :edited_at
      t.datetime :reviewed_at
      t.integer :endorsement_count, null: false, default: 0
      t.integer :lock_version, null: false, default: 0
      t.timestamps
    end
    add_index :classification_states, :kind
  end
end
