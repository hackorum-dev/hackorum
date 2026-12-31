# frozen_string_literal: true

module Settings
  class SendAuthController < Settings::BaseController
    # also without the email_sending feature, the grant is still stored then
    def destroy
      token = nil
      change_access do |authorized|
        identity = current_user.identities.find(params[:identity_id])
        authorized.call
        token = identity.take_grant!
      end
      Identity.revoke_remotely(token)
      redirect_to settings_account_path, notice: "Sending authorization revoked."
    end
  end
end
