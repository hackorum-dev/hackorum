class AddPayloadStatsToPatchCiRuns < ActiveRecord::Migration[8.0]
  def change
    change_table :patch_ci_runs, bulk: true do |t|
      t.bigint :ccache_hit, :ccache_miss
      t.boolean :build_ok, :has_ingest_error
    end
  end
end
