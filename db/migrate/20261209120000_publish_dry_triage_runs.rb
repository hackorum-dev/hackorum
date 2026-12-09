class PublishDryTriageRuns < ActiveRecord::Migration[8.0]
  def up
    execute "UPDATE triage_runs SET held = NULL WHERE held = 'dry'"
  end

  def down; end
end
