# frozen_string_literal: true

# Changes who is in a team, or invited to it.
# Lock order, here and in AccountDeletionService: users by id, teams by id, invitations by id.
# User locks leave out key shares, plain inserts that refer to the user don't wait.
class TeamRoster
  class Error < StandardError; end

  USER_LOCK = "FOR NO KEY UPDATE"
  INVITE_LIMIT = 20
  INVITE_PERIOD = 24.hours

  def self.create_team!(attributes, creator:)
    Team.transaction do
      creator.lock!(USER_LOCK)
      raise Error, "Your account is not active" unless User.active.exists?(creator.id)

      Team.create!(attributes).tap { |team| TeamMember.add_member(team:, user: creator, role: :admin) }
    end
  end

  # returns the team
  def self.accept!(invitation_id, user:)
    Team.transaction do
      user.lock!(USER_LOCK)
      raise ActiveRecord::RecordNotFound unless User.active.exists?(user.id)

      team = Team.lock.find(user.team_invitations.find(invitation_id).team_id)
      invitation = user.team_invitations.lock.find(invitation_id)
      TeamMember.add_member(team:, user:)
      invitation.destroy!
      team
    end
  end

  def self.decline!(invitation_id, user:)
    TeamInvitation.transaction { user.team_invitations.lock.find(invitation_id).destroy! }
  end

  def initialize(team, actor:)
    @team = team
    @actor = actor
  end

  def update_team(attributes)
    as_admin { team.update(attributes) }
  end

  def delete_team!
    as_admin do
      team.team_invitations.order(:id).lock.load
      team.destroy!
    end
  end

  def invite!(username)
    name = NameReservation.normalize(username)
    user_id = NameReservation.find_by(name:, owner_type: "User")&.owner_id
    Team.transaction do
      users = User.where(id: [ actor.id, user_id ].compact).order(:id).lock(USER_LOCK).index_by(&:id)
      as_admin do
        invited = users[user_id]
        check_invited!(invited, name)
        count_invitation!(users.fetch(actor.id))
        team.team_invitations.create!(user: invited, inviter: actor)
      end
    end
  end

  def withdraw!(invitation_id)
    as_admin do
      invitation = team.team_invitations.lock.find_by(id: invitation_id)
      raise Error, "This invitation is not open any more" unless invitation

      invitation.destroy!
    end
  end

  def change_role!(membership_id, role)
    as_admin do
      membership = team.team_members.find(membership_id)
      # the acting admin stays one, so the team keeps an admin
      raise Error, "You cannot remove your own admin status" if membership.user_id == actor.id && role != "admin"

      membership.update!(role: role)
    end
  end

  # returns :left or :removed
  def remove!(membership_id)
    with_team do
      own = team.team_members.find_by(id: membership_id, user_id: actor.id)
      require_admin! unless own
      membership = own || team.team_members.find(membership_id)
      if team.last_admin?(membership)
        raise Error, own ? "You cannot leave as the last admin" : "Cannot remove the last admin"
      end

      membership.destroy!
      own ? :left : :removed
    end
  end

  private

  attr_reader :team, :actor

  def as_admin
    with_team do
      require_admin!
      yield
    end
  end

  def with_team
    Team.transaction do
      team.lock!
      raise ActiveRecord::RecordNotFound unless team.accessible_to?(actor)

      yield
    end
  end

  # the name can belong to somebody else since the lookup
  def check_invited!(user, name)
    unless user&.verified? && user.deleted_at.nil? && NameReservation.normalize(user.username) == name
      raise Error, "There is no active user with this name"
    end
    raise Error, "#{user.username} is already a member" if team.member?(user)
    raise Error, "#{user.username} is already invited" if team.team_invitations.exists?(user:)
  end

  def count_invitation!(sender)
    now = Time.current
    since = sender.team_invites_since
    since, count = since && now < since + INVITE_PERIOD ? [ since, sender.team_invites_count ] : [ now, 0 ]
    if count >= INVITE_LIMIT
      raise Error, "You can send #{INVITE_LIMIT} invitations in 24 hours, try again later"
    end

    WebDatabaseBudget.authorized { sender.update_columns(team_invites_since: since, team_invites_count: count + 1) }
  end

  def require_admin!
    raise Error, "Admins only" unless team.admin?(actor)
  end
end
