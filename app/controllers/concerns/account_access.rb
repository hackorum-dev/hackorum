# frozen_string_literal: true

# Changes of the access to an account. They run under its lock, and only if the session has not ended.
module AccountAccess
  extend ActiveSupport::Concern

  class Error < StandardError; end
  class SessionEnded < Error; end
  class ConfirmationMissing < Error; end
  class NotAdmin < Error; end
  # the message is for the user
  class Refused < Error; end

  CONFIRMATION_TTL = 10.minutes
  CONFIRMED_KEY = :confirmed_at
  CONFIRM_RETURN_KEY = :confirm_return_to

  SESSION_ENDED = "Your session has ended, nothing was changed. Please sign in again."

  included do
    rescue_from SessionEnded, with: :session_ended
    rescue_from ConfirmationMissing, with: :ask_for_confirmation
    rescue_from NotAdmin, with: :refuse_admin
    rescue_from(Refused) { |error| redirect_to access_page, alert: error.message }
    helper_method :recently_confirmed?
  end

  private

  # Yields what ends the time limit of the checks, see WebDatabaseBudget.write_scope.
  # accounts: others that it changes, admins: it can take an admin away.
  def change_access(*accounts, admins: false, **checks)
    WebDatabaseBudget.write_scope do |authorized|
      User.transaction do
        User.lock_admins if admins
        User.lock_accounts(current_user, *accounts)
        verify_access!(**checks)
        yield authorized
      end
    end
  end

  # under the lock of the account
  def verify_access!(confirmed: false, admin: false, feature: nil)
    raise SessionEnded unless session_current?
    raise NotAdmin if admin && !current_user.admin?
    raise Refused, "Not authorized." if feature && !current_user.has_feature?(feature)
    raise ConfirmationMissing if confirmed && !recently_confirmed?
  end

  def session_current?
    current_user.session_current?(session)
  end

  # A limit for the changes that send a mail. Refuses the change when it is reached, so there is none without its mail.
  def allow_change!(column, authorized)
    if (free_at = current_user.limited_until(column))
      raise Refused, "There were too many changes like this in the last hour. It is possible again after #{helpers.utc_time(free_at)}."
    end

    authorized.call
    current_user.count!(column)
  end

  def confirmed!
    session[CONFIRMED_KEY] = Time.current.to_i
  end

  def recently_confirmed?
    session[CONFIRMED_KEY].is_a?(Integer) && session[CONFIRMED_KEY] > CONFIRMATION_TTL.ago.to_i
  end

  # After the commit of a change that ended the sessions. The time of the last confirmation stays.
  def renew_session
    session[:auth_fp] = current_user.session_fingerprint
  end

  def session_ended
    reset_session
    redirect_to new_session_path, alert: SESSION_ENDED
  end

  def refuse_admin
    redirect_to root_path, alert: "You do not have permission to access this page"
  end

  def ask_for_confirmation
    session[CONFIRM_RETURN_KEY] = access_page
    redirect_to settings_confirmation_path, alert: "Confirm who you are first. Nothing was changed yet, repeat the change after that."
  end

  # where the user goes on after a refusal or the confirmation
  def access_page = settings_account_path

  def redirect_to_confirmed
    redirect_to session.delete(CONFIRM_RETURN_KEY) || settings_account_path, notice: "Confirmed, you can make the change now."
  end
end
