class RegistrationsController < ApplicationController
  NEUTRAL_NOTICE = "If this email is not already registered, a verification email has been sent. Please check your inbox."

  rate_limit to: 5, within: 1.hour, only: :create, name: "create",
    with: -> { redirect_to new_registration_path, alert: "Too many requests. Try again later." }

  def new
  end

  def create
    raw_email = params[:email].is_a?(String) ? params[:email] : nil
    email = EmailNormalizer.normalize(raw_email)
    unless email&.match?(URI::MailTo::EMAIL_REGEXP)
      return redirect_to new_registration_path, alert: "A valid email is required."
    end

    unless Alias.claimed_by_other?(email, nil)
      token, raw = UserToken.issue!(
        purpose: "register",
        user: nil,
        email: email,
        ttl: UserToken::REGISTER_TTL
      )
      begin
        UserMailer.verification_email(token, raw).deliver_now
      rescue StandardError => e
        Rails.logger.error("Registration verification mail failed for token #{token.id}: #{e.class}: #{e.message}")
        token.destroy
      end
    end

    redirect_to root_path, notice: NEUTRAL_NOTICE
  end
end
