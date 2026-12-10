class CreateWikiEditsFromBugEdits < ActiveRecord::Migration[8.0]
  CLASSIFICATION_KINDS = %w[group group_merge group_release group_auto].freeze

  def up
    rename_table :bug_edits, :wiki_edits
    add_column :wiki_edits, :domain, :string
    add_column :wiki_edits, :feature_group_id, :bigint
    execute "UPDATE wiki_edits SET domain = 'bug'"
    execute "UPDATE wiki_edits SET domain = 'classification' WHERE kind IN (#{CLASSIFICATION_KINDS.map { |k| "'#{k}'" }.join(', ')})"
    change_column_null :wiki_edits, :domain, false
    change_column_null :wiki_edits, :topic_id, true

    remove_index :wiki_edits, %i[topic_id id]
    add_index :wiki_edits, %i[domain topic_id id]
    add_index :wiki_edits, %i[domain feature_group_id id]
    add_foreign_key :wiki_edits, :feature_groups
    add_check_constraint :wiki_edits, "(topic_id IS NULL) <> (feature_group_id IS NULL)", name: "wiki_edits_one_target"

    execute "UPDATE activities SET subject_type = 'WikiEdit' WHERE subject_type = 'BugEdit'"
  end

  def down
    execute "UPDATE activities SET subject_type = 'BugEdit' WHERE subject_type = 'WikiEdit'"
    execute "DELETE FROM wiki_edits WHERE topic_id IS NULL OR domain = 'tree'"

    remove_check_constraint :wiki_edits, name: "wiki_edits_one_target"
    remove_foreign_key :wiki_edits, :feature_groups
    remove_index :wiki_edits, %i[domain feature_group_id id]
    remove_index :wiki_edits, %i[domain topic_id id]
    change_column_null :wiki_edits, :topic_id, false
    remove_column :wiki_edits, :feature_group_id
    remove_column :wiki_edits, :domain
    add_index :wiki_edits, %i[topic_id id]
    rename_table :wiki_edits, :bug_edits
  end
end
