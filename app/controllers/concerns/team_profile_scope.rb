module TeamProfileScope
  extend ActiveSupport::Concern

  include TeamAccess

  included do
    before_action :load_team
  end

  private

  def load_team
    load_accessible_team(name: params[:name])
    return if performed?

    @member_person_ids = @team.users.joins(:person).pluck("people.id").to_set
  end

  def activity_person_ids
    @member_person_ids
  end
end
