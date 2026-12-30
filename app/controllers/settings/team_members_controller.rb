# frozen_string_literal: true

module Settings
  class TeamMembersController < Settings::BaseController
    include TeamAccess

    before_action :set_team
    rescue_from TeamRoster::Error, with: :refuse_team_change

    def create
      team_roster.add_member!(params[:username])
      redirect_to settings_team_path(@team), notice: "User added to team"
    rescue ActiveRecord::RecordInvalid => e
      redirect_to settings_team_path(@team), alert: e.record.errors.full_messages.to_sentence
    end

    def update
      team_roster.change_role!(params[:id], params[:role].to_s)
      redirect_to settings_team_path(@team), notice: "Member role updated"
    rescue ActiveRecord::RecordInvalid => e
      redirect_to settings_team_path(@team), alert: e.record.errors.full_messages.to_sentence
    end

    def destroy
      if team_roster.remove!(params[:id]) == :left
        redirect_to settings_teams_path, notice: "You left the team"
      else
        redirect_to settings_team_path(@team), notice: "Member removed"
      end
    end

    private

    def set_team
      load_accessible_team(id: params[:team_id])
    end
  end
end
