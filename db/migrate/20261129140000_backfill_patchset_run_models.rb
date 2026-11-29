class BackfillPatchsetRunModels < ActiveRecord::Migration[8.0]
  # every run so far used the lineage profile without -m / effort flags
  def up
    execute "UPDATE patchset_runs SET model = 'gpt-6-astra' WHERE model IS NULL AND started_at IS NOT NULL"
    execute "UPDATE patchset_runs SET effort = 'high' WHERE effort IS NULL AND started_at IS NOT NULL"
  end

  def down
  end
end
