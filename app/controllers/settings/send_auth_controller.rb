# frozen_string_literal: true

module Settings
  class SendAuthController < Settings::BaseController
    # also without the email_sending feature, the grant is still stored then
    def destroy
      identity = current_user.identities.find(params[:identity_id])
      WebDatabaseBudget.authorized { identity.revoke_grant! }
      redirect_to settings_account_path, notice: "Sending authorization revoked."
    end
  end
end
