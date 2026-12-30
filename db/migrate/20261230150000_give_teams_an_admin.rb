# The last admin check had no lock, two admins could leave at the same time.
class GiveTeamsAnAdmin < ActiveRecord::Migration[8.0]
  def up
    changed = exec_update(<<~SQL)
      UPDATE team_members SET role = 'admin', updated_at = now()
      WHERE id IN (
        SELECT DISTINCT ON (team_id) id
        FROM team_members oldest
        WHERE NOT EXISTS (
          SELECT 1 FROM team_members admins
          WHERE admins.team_id = oldest.team_id AND admins.role = 'admin'
        )
        ORDER BY team_id, created_at, id
      )
    SQL
    say "teams that got an admin: #{changed}"
  end

  def down
  end
end
