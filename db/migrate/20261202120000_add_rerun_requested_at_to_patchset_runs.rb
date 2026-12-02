class AddRerunRequestedAtToPatchsetRuns < ActiveRecord::Migration[8.0]
  def change
    add_column :patchset_runs, :rerun_requested_at, :datetime
  end
end
