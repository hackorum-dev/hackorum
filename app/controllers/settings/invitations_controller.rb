# frozen_string_literal: true

module Settings
  class InvitationsController < Settings::BaseController
    def accept
      team = TeamRoster.accept!(params[:id], user: current_user)
      redirect_to settings_team_path(team), notice: "You joined #{team.name}"
    end

    def decline
      TeamRoster.decline!(params[:id], user: current_user)
      redirect_to settings_teams_path, notice: "Invitation declined"
    end
  end
end
