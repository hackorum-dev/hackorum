# frozen_string_literal: true

module Settings
  class ConfirmationsController < Settings::BaseController
    PAGES = %w[account password mailbox deletion].freeze

    def show
      page = params[:from].to_s
      session[CONFIRM_RETURN_KEY] = url_for([ :settings, page.to_sym, only_path: true ]) if PAGES.include?(page)
      @identities = current_user.identities.where(provider: "google_oauth2").order(:email).to_a
    end

    def create
      alert = nil
      change_access { |authorized| alert = check_password(authorized) }
      return redirect_to settings_confirmation_path, alert: alert if alert

      confirmed!
      redirect_to_confirmed
    end

    private

    # returns what is wrong
    def check_password(authorized)
      return "Your account has no password." if current_user.password_digest.blank?

      free_at = current_user.limited_until(:wrong_password_times)
      return "Too many wrong passwords. Try again after #{helpers.utc_time(free_at)}, or sign out and sign in again." if free_at
      return if current_user.authenticate(params[:password].to_s)

      authorized.call
      current_user.count!(:wrong_password_times)
      "The password is wrong."
    end
  end
end
