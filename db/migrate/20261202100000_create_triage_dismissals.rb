class CreateTriageDismissals < ActiveRecord::Migration[8.0]
  def change
    create_table :triage_dismissals do |t|
      t.references :topic, null: false, foreign_key: true
      t.references :other_topic, foreign_key: { to_table: :topics }
      t.references :commit, foreign_key: true
      t.references :dismissed_by, foreign_key: { to_table: :users }
      t.string :reason
      t.timestamps
    end

    add_check_constraint :triage_dismissals,
                         "(other_topic_id IS NULL) <> (commit_id IS NULL)", name: "triage_dismissals_one_target"
    add_index :triage_dismissals, [ :topic_id, :other_topic_id ], unique: true,
              where: "other_topic_id IS NOT NULL", name: "index_triage_dismissals_on_pair"
    add_index :triage_dismissals, [ :topic_id, :commit_id ], unique: true,
              where: "commit_id IS NOT NULL", name: "index_triage_dismissals_on_commit"
  end
end
