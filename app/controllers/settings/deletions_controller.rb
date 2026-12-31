# frozen_string_literal: true

module Settings
  class DeletionsController < Settings::BaseController
    def show
    end

    def create
      unless params[:confirmation].to_s.strip == "DELETE"
        return redirect_to settings_deletion_path, alert: "Please type DELETE to confirm."
      end

      AccountDeletionService.new(current_user).call { verify_access!(confirmed: true) }
      reset_session
      redirect_to root_path, notice: "Your account has been deleted."
    rescue AccountDeletionService::LastSiteAdmin
      redirect_to settings_deletion_path, alert: "You are the only admin of this site. Make somebody else admin first."
    rescue AccountDeletionService::LastAdmin => e
      redirect_to settings_deletion_path,
                  alert: "You are the only admin of #{e.teams.map(&:name).join(', ')}. Hand over admin or delete the team first."
    end

    private

    def access_page = settings_deletion_path

    def active_settings_section
      :deletion
    end
  end
end
