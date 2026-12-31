# frozen_string_literal: true

module Settings
  class PasswordsController < Settings::BaseController
    def show
    end

    def update_current
      error = nil
      change_access(confirmed: true) do |authorized|
        error = change_password(authorized)
      end
      return redirect_to settings_password_path, alert: error if error

      renew_session
      redirect_to settings_password_path, notice: "Password updated. You are signed out everywhere else."
    end

    private

    def access_page = settings_password_path

    # returns what is wrong
    def change_password(authorized)
      user = current_user
      user.assign_attributes(password: params[:password], password_confirmation: params[:password_confirmation])
      return user.errors.full_messages.to_sentence unless user.valid?(:password_change)

      authorized.call
      notice = AccessNotice.new(user)
      notice.password_changed(first: user.password_digest_was.blank?)
      user.save!(validate: false)
      UserToken.end_password_resets!(user)
      nil
    end

    def active_settings_section
      :password
    end
  end
end
