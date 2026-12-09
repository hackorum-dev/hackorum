class CreateBugThreads < ActiveRecord::Migration[8.0]
  def change
    create_table :bug_threads do |t|
      t.references :topic, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.datetime :reported_at, null: false
      t.boolean :has_replies, null: false, default: false
      t.boolean :has_patch, null: false, default: false
      t.boolean :in_commitfest, null: false, default: false
      t.datetime :fixed_at
      t.datetime :refreshed_at, null: false
    end
    add_index :bug_threads, :reported_at
  end
end
