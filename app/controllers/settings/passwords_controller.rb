# frozen_string_literal: true

module Settings
  class PasswordsController < Settings::BaseController
    def show
    end

    def update_current
      error = nil
      change_access do |authorized|
        error = change_password(authorized)
      end
      return redirect_to settings_password_path, alert: error if error

      renew_session
      redirect_to settings_password_path, notice: "Password updated. You are signed out everywhere else."
    end

    private

    # returns what is wrong
    def change_password(authorized)
      user = current_user
      if user.password_digest.present? && !user.authenticate(params[:current_password])
        return "Current password is incorrect"
      end

      user.assign_attributes(password: params[:password], password_confirmation: params[:password_confirmation])
      return user.errors.full_messages.to_sentence unless user.valid?(:password_change)

      authorized.call
      user.save!(validate: false)
      UserToken.end_password_resets!(user)
      nil
    end

    def active_settings_section
      :password
    end
  end
end
