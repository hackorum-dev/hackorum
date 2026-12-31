# frozen_string_literal: true

# Changes of the access to an account. They run under its lock, and only if the session has not ended.
module AccountAccess
  extend ActiveSupport::Concern

  class Error < StandardError; end
  class SessionEnded < Error; end

  SESSION_ENDED = "Your session has ended, nothing was changed. Please sign in again."

  included do
    rescue_from SessionEnded, with: :session_ended
  end

  private

  # yields what ends the time limit of the checks, see WebDatabaseBudget.write_scope
  def change_access
    WebDatabaseBudget.write_scope do |authorized|
      User.transaction do
        User.lock_accounts(current_user)
        verify_access!
        yield authorized
      end
    end
  end

  # under the lock of the account
  def verify_access!
    raise SessionEnded unless session_current?
  end

  def session_current?
    current_user.session_current?(session)
  end

  # after the commit of a change that ended the sessions
  def renew_session
    session[:auth_fp] = current_user.session_fingerprint
  end

  def session_ended
    reset_session
    redirect_to new_session_path, alert: SESSION_ENDED
  end
end
