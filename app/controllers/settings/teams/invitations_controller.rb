# frozen_string_literal: true

module Settings
  module Teams
    class InvitationsController < Settings::BaseController
      include TeamAccess

      before_action :set_team
      rescue_from TeamRoster::Error, with: :refuse_team_change

      def create
        invitation = team_roster.invite!(params[:username])
        redirect_to settings_team_path(@team), notice: "#{invitation.user.username} was invited"
      end

      def destroy
        team_roster.withdraw!(params[:id])
        redirect_to settings_team_path(@team), notice: "Invitation withdrawn"
      end

      private

      def set_team
        load_accessible_team(id: params[:team_id])
      end
    end
  end
end
