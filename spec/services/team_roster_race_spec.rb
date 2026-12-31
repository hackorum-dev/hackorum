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
    TeamInvitation.where(team_id: teams).delete_all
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
    other_process = PG.connect(ActiveRecord::Base.lease_connection.raw_connection.conninfo_hash.compact)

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

  def inviting(team, admin, user)
    roster(team, admin).call { |r| r.invite!(user.username) }
  end

  def withdrawing(invitation, admin)
    roster(invitation.team, admin).call { |r| r.withdraw!(invitation.id) }
  end

  def accepting(invitation)
    user = User.find(invitation.user_id)
    -> { described_class.accept!(invitation.id, user: user) }
  end

  def declining(invitation)
    user = User.find(invitation.user_id)
    -> { described_class.decline!(invitation.id, user: user) }
  end

  describe "inviting" do
    let(:anna) { new_user("race-anna") }
    let(:bert) { new_user("race-bert") }
    let(:carl) { new_user("race-carl") }
    let!(:team) { new_team("race-team", admins: [ anna, bert ]) }

    def refused_with(message) = be_a(TeamRoster::Error).and(have_attributes(message: message))

    it "stores one invitation if two admins invite the same user" do
      first, second = race(inviting(team, anna, carl), inviting(team, bert, carl))

      expect(second).to refused_with("race-carl is already invited")
      expect(TeamInvitation.all).to eq([ first ])
      expect(bert.reload.team_invites_count).to eq(0)
    end

    it "sends the last one below the limit once" do
      other = new_team("race-other", admins: [ anna ])
      anna.update_columns(team_invites_since: 1.hour.ago, team_invites_count: 19)

      _first, second = race(inviting(team, anna, carl), inviting(other, anna, carl))

      expect(second).to refused_with(/20 invitations/)
      expect(TeamInvitation.count).to eq(1)
      expect(anna.reload.team_invites_count).to eq(20)
    end

    it "reaches nobody if the invited user deletes the account first" do
      _first, second = race(deleting_account(carl), inviting(team, anna, carl))

      expect(second).to refused_with("There is no active user with this name")
      expect(TeamInvitation.count).to eq(0)
    end

    it "is removed if the invited user deletes the account second" do
      _first, second = race(inviting(team, anna, carl), deleting_account(carl))

      expect(second).not_to be_a(Exception)
      expect(TeamInvitation.count).to eq(0)
    end

    it "stores nothing if the sender deletes the account first" do
      team.update!(visibility: :visible)
      _first, second = race(deleting_account(anna), inviting(team, anna, carl))

      expect(second).to refused_with("Admins only")
      expect(TeamInvitation.count).to eq(0)
      expect(anna.reload).to have_attributes(team_invites_since: nil, team_invites_count: 0)
    end

    it "loses the sender if the sender deletes the account second" do
      _first, second = race(inviting(team, anna, carl), deleting_account(anna))

      expect(second).not_to be_a(Exception)
      expect(TeamInvitation.sole).to have_attributes(user: carl, inviter: nil)
      expect(anna.reload).to have_attributes(team_invites_since: nil, team_invites_count: 0)
    end

    it "does not reach the user under a name given up at the same time" do
      renamed = User.find(carl.id)
      _first, second = race(-> { renamed.update!(username: "race-new-name") }, inviting(team, anna, carl))

      expect(second).to refused_with("There is no active user with this name")
      expect(TeamInvitation.count).to eq(0)
    end

    it "is refused, like withdrawing, for an admin who is demoted at the same time" do
      invitation = create(:team_invitation, team: team, user: carl, inviter: anna)
      dora = new_user("race-dora")

      [ inviting(team, bert, dora), withdrawing(invitation, bert) ].each do |change|
        _first, second = race(demoting(team, anna, bert), change)

        expect(second).to refused_with("Admins only")
        membership(team, bert).update!(role: "admin")
      end
      expect(TeamInvitation.all).to eq([ invitation ])
    end

    it "locks two users who invite each other in the same order" do
      other = new_team("race-other", admins: [ bert ])

      results = queue_up_behind(anna, inviting(new_team("race-third", admins: [ anna ]), anna, bert), inviting(other, bert, anna)) do
        expect(locked_elsewhere?(bert)).to be(false)
      end

      expect(results).to all(be_a(TeamInvitation))
    end
  end

  describe "accepting" do
    let(:anna) { new_user("race-anna") }
    let(:carl) { new_user("race-carl") }
    let(:team) { new_team("race-team", admins: [ anna ]) }
    let!(:invitation) { create(:team_invitation, team: team, user: carl, inviter: anna) }

    it "finds nothing after the invitation was withdrawn or declined" do
      [ withdrawing(invitation, anna), declining(invitation) ].each do |first|
        _first, second = race(first, accepting(invitation))

        expect(second).to be_a(ActiveRecord::RecordNotFound)
        expect(team.member?(carl)).to be(false)
        TeamInvitation.insert!(invitation.attributes)
      end
    end

    it "leaves nothing to withdraw, decline or accept again" do
      [ withdrawing(invitation, anna), declining(invitation), accepting(invitation) ].each do |late|
        _first, second = race(accepting(invitation), late)

        expect(second).to be_a(TeamRoster::Error).or be_a(ActiveRecord::RecordNotFound)
        expect(membership(team, carl)).to be_role_member
        membership(team, carl).destroy!
        TeamInvitation.insert!(invitation.attributes)
      end
    end

    it "waits for the user before it locks the team" do
      results = queue_up_behind(carl, accepting(invitation)) do
        expect(locked_elsewhere?(team)).to be(false)
      end

      expect(results).to eq([ team ])
    end

    it "makes no member of a deleted account" do
      _first, second = race(deleting_account(carl), accepting(invitation))

      expect(second).to be_a(ActiveRecord::RecordNotFound)
      expect(team.member?(carl)).to be(false)
    end

    it "ends with the account if that is deleted second" do
      _first, second = race(accepting(invitation), deleting_account(carl))

      expect(second).not_to be_a(Exception)
      expect(TeamMember.where(user: carl)).to be_empty
    end

    it "finds nothing if the team is deleted first" do
      _first, second = race(roster(team, anna).call { |r| r.delete_team! }, accepting(invitation))

      expect(second).to be_a(ActiveRecord::RecordNotFound)
      expect(TeamInvitation.count).to eq(0)
    end
  end

  describe "several invitations at once" do
    let(:anna) { new_user("race-anna") }
    let(:bert) { new_user("race-bert") }
    let(:team) { new_team("race-team", admins: [ new_user("race-boss") ]) }
    let(:other) { new_team("race-other", admins: [ new_user("race-other-boss") ]) }

    it "are locked in the same order by two former senders who delete their accounts" do
      first = create(:team_invitation, team: team, user: bert, inviter: anna)
      second = create(:team_invitation, team: other, user: anna, inviter: bert)

      results = queue_up_behind(first, deleting_account(anna), deleting_account(bert)) do
        expect(locked_elsewhere?(second)).to be(false)
      end

      expect(results.grep(Exception)).to be_empty
      expect(TeamInvitation.count).to eq(0)
    end

    it "are locked in the same order by deleting a team and an account" do
      carl = new_user("race-carl")
      first = create(:team_invitation, team: team, user: anna, inviter: bert)
      second = create(:team_invitation, team: team, user: carl, inviter: anna)
      boss = team.team_members.sole.user

      results = queue_up_behind(first, roster(team, boss).call { |r| r.delete_team! }, deleting_account(anna)) do
        expect(locked_elsewhere?(second)).to be(false)
      end

      expect(results.grep(Exception)).to be_empty
      expect(TeamInvitation.count).to eq(0)
      expect(anna.reload.deleted_at).to be_present
    end
  end
end
