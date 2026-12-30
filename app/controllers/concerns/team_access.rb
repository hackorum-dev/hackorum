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

  def team_roster
    TeamRoster.new(@team, actor: current_user)
  end

  def refuse_team_change(error)
    redirect_to @team ? settings_team_path(@team) : settings_teams_path, alert: error.message
  end
end
