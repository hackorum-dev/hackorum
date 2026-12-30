# frozen_string_literal: true

# Changes who is in a team.
# Lock order, here and in AccountDeletionService: users by id, then teams by id.
# User locks leave out key shares, plain inserts that refer to the user don't wait.
class TeamRoster
  class Error < StandardError; end

  USER_LOCK = "FOR NO KEY UPDATE"

  def self.create_team!(attributes, creator:)
    Team.transaction do
      creator.lock!(USER_LOCK)
      raise Error, "Your account is not active" unless User.active.exists?(creator.id)

      Team.create!(attributes).tap { |team| TeamMember.add_member(team:, user: creator, role: :admin) }
    end
  end

  def initialize(team, actor:)
    @team = team
    @actor = actor
  end

  def update_team(attributes)
    as_admin { team.update(attributes) }
  end

  def delete_team!
    as_admin { team.destroy! }
  end

  def add_member!(username)
    invited = User.active.find_by(username: username.to_s.strip)
    Team.transaction do
      invited&.lock!(USER_LOCK)
      as_admin do
        raise Error, "User not found" unless invited && User.active.exists?(invited.id)

        TeamMember.add_member(team:, user: invited)
      end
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

  def require_admin!
    raise Error, "Admins only" unless team.admin?(actor)
  end
end
