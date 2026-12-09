class AddRelationToTriageLinks < ActiveRecord::Migration[8.0]
  def change
    add_column :triage_links, :relation, :string, null: false, default: "same_bug"
    add_check_constraint :triage_links, "relation IN ('same_bug', 'fix_together')", name: "triage_links_relation"
  end
end
