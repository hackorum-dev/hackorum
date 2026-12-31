# frozen_string_literal: true

module Settings
  class IdentitiesController < Settings::BaseController
    def destroy
      identity = token = nil
      change_access(confirmed: true) do |authorized|
        identity = current_user.identities.lock.find(params[:id])
        unless current_user.sign_in_way_left?(without_identity: identity)
          raise AccountAccess::Refused, "This is the only way to sign in to your account. Set a password and verify an address first."
        end

        authorized.call
        AccessNotice.new(current_user).google_disconnected(identity.email.presence || identity.uid)
        token = identity.disconnect!
        current_user.end_sessions!
      end
      renew_session
      session.delete(CONFIRMED_KEY)
      Identity.revoke_remotely(token)
      redirect_to settings_account_path, notice: disconnected_notice(identity)
    end

    private

    def disconnected_notice(identity)
      notice = "Google login disconnected, you are signed out everywhere else."
      return notice unless current_user.verified_address?(identity.email)

      "#{notice} The address #{identity.email} is still on your account, a reset link can be sent to it."
    end
  end
end
