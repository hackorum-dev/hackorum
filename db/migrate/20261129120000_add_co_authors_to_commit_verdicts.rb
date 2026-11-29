class AddCoAuthorsToCommitVerdicts < ActiveRecord::Migration[8.0]
  def change
    add_column :commit_verdicts, :co_authors, :jsonb, null: false, default: []
  end
end
