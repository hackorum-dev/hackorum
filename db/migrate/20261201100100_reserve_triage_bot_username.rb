class ReserveTriageBotUsername < ActiveRecord::Migration[8.0]
  # held for the system until Triage::Setup creates the bot
  def up
    execute <<~SQL.squish
      INSERT INTO name_reservations (name, owner_type, owner_id, created_at, updated_at)
      SELECT 'hackorum-triage', 'System', 0, now(), now()
      WHERE NOT EXISTS (SELECT 1 FROM name_reservations WHERE name = 'hackorum-triage')
        AND NOT EXISTS (SELECT 1 FROM users WHERE lower(username) = 'hackorum-triage')
    SQL
  end

  def down
    execute "DELETE FROM name_reservations WHERE name = 'hackorum-triage' AND owner_type = 'System' AND owner_id = 0"
  end
end
