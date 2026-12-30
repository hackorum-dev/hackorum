class CreateTeamInvitations < ActiveRecord::Migration[8.0]
  def change
    create_table :team_invitations do |t|
      t.references :team, null: false, foreign_key: true, index: false
      t.references :user, null: false, foreign_key: true
      t.references :inviter, foreign_key: { to_table: :users }
      t.datetime :created_at, null: false
      t.index [ :team_id, :user_id ], unique: true
    end

    # limit of the sender, kept when a team or an invitation is deleted
    change_table :users, bulk: true do |t|
      t.datetime :team_invites_since
      t.integer :team_invites_count, null: false, default: 0
    end
  end
end
