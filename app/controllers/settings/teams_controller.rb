# frozen_string_literal: true

module Settings
  class TeamsController < Settings::BaseController
    include TeamAccess

    skip_before_action :require_authentication, only: [ :index, :show ]
    before_action :set_team, only: [ :show, :update, :destroy ]
    rescue_from TeamRoster::Error, with: :refuse_team_change

    def index
      @your_teams = user_signed_in? ? current_user.teams.includes(team_members: :user) : []
      @invitations = user_signed_in? ? current_user.team_invitations.includes(:team, :inviter).order(:id) : []
    end

    def show
      @team_members = @team.team_members.includes(user: { person: :default_alias }).to_a
      Person.preload_safe_public_names(@team_members.filter_map { |m| m.user&.person })
      @is_member = user_signed_in? && @team.member?(current_user)
      @can_manage = user_signed_in? && @team.admin?(current_user)
      @invitations = @can_manage ? @team.team_invitations.includes(:user).order(:id) : []
    end

    def create
      @team = TeamRoster.create_team!(team_params, creator: current_user)
      redirect_to settings_team_path(@team), notice: "Team created"
    rescue ActiveRecord::RecordInvalid => e
      redirect_to settings_teams_path, alert: e.record.errors.full_messages.to_sentence
    end

    def update
      if team_roster.update_team(team_update_params)
        redirect_to settings_team_path(@team), notice: "Team settings updated"
      else
        redirect_to settings_team_path(@team), alert: @team.errors.full_messages.to_sentence
      end
    end

    def destroy
      team_roster.delete_team!
      redirect_to settings_teams_path, notice: "Team deleted"
    end

    private

    def active_settings_section
      :teams
    end

    def set_team
      load_accessible_team(id: params[:id])
    end

    def team_params
      params.require(:team).permit(:name)
    end

    def team_update_params
      params.require(:team).permit(:visibility)
    end
  end
end
