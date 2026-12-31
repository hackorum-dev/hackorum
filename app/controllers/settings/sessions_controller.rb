# frozen_string_literal: true

module Settings
  class SessionsController < Settings::BaseController
    # all others, this one stays
    def destroy
      change_access do |authorized|
        authorized.call
        current_user.end_sessions!
      end
      renew_session
      redirect_to settings_account_path, notice: "Signed out everywhere else."
    end
  end
end
