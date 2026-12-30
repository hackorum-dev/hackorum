require "rails_helper"
require Rails.root.join("db/migrate/20261230150000_give_teams_an_admin")

RSpec.describe GiveTeamsAnAdmin do
  def roles = TeamMember.order(:id).pluck(:id, :role).to_h

  it "makes the oldest member of a team without an admin its admin, and changes nothing else" do
    joined = 1.year.ago
    managed = create(:team)
    create(:team_member, team: managed, created_at: joined - 1.day)
    create(:team_member, team: managed, role: "admin", created_at: joined)
    orphaned = create(:team)
    create(:team_member, team: orphaned, created_at: joined + 1.day)
    oldest = create(:team_member, team: orphaned, created_at: joined)
    create(:team_member, team: orphaned, created_at: joined)
    empty = create(:team)
    before = roles

    expect { described_class.new.up }.to output(/teams that got an admin: 1$/).to_stdout

    expect(roles).to eq(before.merge(oldest.id => "admin"))
    expect(empty.team_members).to be_empty
  end
end
