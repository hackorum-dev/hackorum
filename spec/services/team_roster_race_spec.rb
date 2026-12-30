require "rails_helper"

RSpec.describe TeamRoster, "with two sessions" do
  include RaceHelper

  self.use_transactional_tests = false

  let(:known) { {} }

  before { known[:counts] = row_counts }
  after { clean_up }

  def row_counts
    connection = ActiveRecord::Base.lease_connection
    connection.tables.to_h { |table| [ table, connection.select_value("SELECT count(*) FROM #{connection.quote_table_name(table)}") ] }
  end

  def clean_up
    users = known.fetch(:users, [])
    teams = TeamMember.where(user_id: users.map(&:id)).pluck(:team_id) + known.fetch(:teams, []).map(&:id)
    TeamMember.where(team_id: teams).delete_all
    Team.where(id: teams).delete_all
    NameReservation.where(owner_type: "Team", owner_id: teams).or(NameReservation.where(owner_type: "User", owner_id: users.map(&:id))).delete_all
    User.where(id: users.map(&:id)).delete_all
    Person.where(id: users.map(&:person_id)).delete_all
    expect(row_counts).to eq(known[:counts])
  end

  def new_user(name)
    create(:user, username: name).tap { |user| (known[:users] ||= []) << user }
  end

  def new_team(name, admins: [], members: [])
    team = create(:team, name: name)
    (known[:teams] ||= []) << team
    admins.each { |user| create(:team_member, team: team, user: user, role: "admin") }
    members.each { |user| create(:team_member, team: team, user: user) }
    team
  end

  # Each session has its own records, and asked about the roles before the lock.
  def roster(team, actor)
    team = Team.find(team.id)
    actor = User.find(actor.id)
    lambda do |&action|
      lambda do
        [ team.accessible_to?(actor), team.admin?(actor) ]
        action.call(described_class.new(team, actor: actor))
      end
    end
  end

  def membership(team, user) = TeamMember.find_by!(team: team, user: user)

  def leaving(team, user)
    id = membership(team, user).id
    roster(team, user).call { |r| r.remove!(id) }
  end

  def demoting(team, admin, other)
    id = membership(team, other).id
    roster(team, admin).call { |r| r.change_role!(id, "member") }
  end

  def deleting_account(user)
    user = User.find(user.id)
    -> { AccountDeletionService.new(user).call }
  end

  def admins_of(team) = TeamMember.where(team: team).role_admin.map(&:user)

  describe "two admins" do
    let(:anna) { new_user("race-anna") }
    let(:bert) { new_user("race-bert") }
    let!(:team) { new_team("race-team", admins: [ anna, bert ]) }

    it "does not let both leave" do
      first, second = race(leaving(team, anna), leaving(team, bert))

      expect(first).to eq(:left)
      expect(second).to be_a(TeamRoster::Error).and have_attributes(message: "You cannot leave as the last admin")
      expect(admins_of(team)).to eq([ bert ])
    end

    it "does not let them demote each other" do
      _first, second = race(demoting(team, anna, bert), demoting(team, bert, anna))

      expect(second).to be_a(TeamRoster::Error).and have_attributes(message: "Admins only")
      expect(admins_of(team)).to eq([ anna ])
    end

    it "does not let both delete their accounts" do
      _first, second = race(deleting_account(anna), deleting_account(bert))

      expect(second).to be_a(AccountDeletionService::LastAdmin).and have_attributes(teams: [ team ])
      expect(admins_of(team)).to eq([ bert ])
      expect(bert.reload.deleted_at).to be_nil
    end

    it "does not let one leave while the other deletes the account" do
      _first, second = race(deleting_account(anna), leaving(team, bert))

      expect(second).to be_a(TeamRoster::Error)
      expect(admins_of(team)).to eq([ bert ])
    end

    it "refuses the changes of an admin who is demoted at the same time" do
      carl = new_user("race-carl")
      create(:team_member, team: team, user: carl)

      [
        roster(team, bert).call { |r| r.update_team(visibility: "open") },
        roster(team, bert).call { |r| r.delete_team! },
        demoting(team, bert, anna)
      ].each do |change|
        _first, second = race(demoting(team, anna, bert), change)

        expect(second).to be_a(TeamRoster::Error).and have_attributes(message: "Admins only")
        membership(team, bert).update!(role: "admin")
      end
      expect(team.reload).to be_visibility_private
    end

    it "answers like an unknown team if the admin was removed at the same time" do
      id = membership(team, bert).id
      _first, second = race(roster(team, anna).call { |r| r.remove!(id) }, roster(team, bert).call { |r| r.update_team(visibility: "open") })

      expect(second).to be_a(ActiveRecord::RecordNotFound)
      expect(team.reload).to be_visibility_private
    end
  end

  # Rails clears the query cache for writes of this process only
  it "does not trust a cached role after a write of another process" do
    anna, bert = new_user("race-anna"), new_user("race-bert")
    team = new_team("race-team", admins: [ anna, bert ])
    id = membership(team, bert).id
    other_process = PG.connect(dbname: ActiveRecord::Base.connection_db_config.database)

    ActiveRecord::Base.cache do
      expect(team.admin?(bert)).to be(true)
      other_process.exec("UPDATE team_members SET role = 'member' WHERE id = #{id}")
      expect(team.admin?(bert)).to be(true)

      expect { described_class.new(team, actor: bert).update_team(visibility: "open") }.to raise_error(TeamRoster::Error, "Admins only")
    end
  ensure
    other_process&.close
  end

  describe "creating a team while the account is deleted" do
    let(:anna) { new_user("race-anna") }

    def creating_team(user)
      user = User.find(user.id)
      -> { described_class.create_team!({ name: "race-new" }, creator: user) }
    end

    it "makes no team if the deletion is first" do
      _first, second = race(deleting_account(anna), creating_team(anna))

      expect(second).to be_a(TeamRoster::Error)
      expect(Team.exists?(name: "race-new")).to be(false)
    end

    it "refuses the deletion if the team is first" do
      first, second = race(creating_team(anna), deleting_account(anna))

      expect(second).to be_a(AccountDeletionService::LastAdmin)
      expect(admins_of(first)).to eq([ anna ])
    end
  end
end
