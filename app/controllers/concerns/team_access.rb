module TeamAccess
  extend ActiveSupport::Concern

  private

  # a team that the viewer can not see gets the same answer as an unknown one
  def load_accessible_team(conditions)
    @team = Team.find_by(conditions)
    return if @team&.accessible_to?(current_user)
    return render_404 if user_signed_in?

    redirect_to new_session_path, alert: "Please sign in"
  end
end
