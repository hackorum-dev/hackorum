class AddInterruptedAttemptsToPatchBranches < ActiveRecord::Migration[8.0]
  def change
    add_column :patch_branches, :interrupted_attempts, :integer, default: 0, null: false
  end
end
