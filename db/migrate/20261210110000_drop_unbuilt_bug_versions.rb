class DropUnbuiltBugVersions < ActiveRecord::Migration[8.0]
  def up
    execute <<~SQL
      WITH built AS (SELECT DISTINCT version FROM triage_checks WHERE NOT custom)
      UPDATE bug_states SET affected_versions = ARRAY(
        SELECT v FROM unnest(bug_states.affected_versions) WITH ORDINALITY AS a(v, i)
        WHERE v IN (SELECT version FROM built) ORDER BY i)
      WHERE EXISTS (SELECT 1 FROM built)
        AND EXISTS (SELECT 1 FROM unnest(bug_states.affected_versions) AS a(v) WHERE v NOT IN (SELECT version FROM built))
    SQL
  end

  def down; end
end
