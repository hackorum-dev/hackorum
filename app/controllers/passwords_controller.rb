class PasswordsController < ApplicationController
  rate_limit to: 5, within: 1.hour, only: :create, name: "create",
    with: -> { redirect_to new_password_path, alert: "Too many requests. Try again later." }
  rate_limit to: 10, within: 3.minutes, only: :update, name: "update",
    with: -> { redirect_to new_password_path, alert: "Too many attempts. Try again later." }

  UPDATED = "Password updated, please sign in. All browsers were signed out. API tokens, reviewer tokens, " \
            "Google logins, email addresses and the mailbox password still work. If somebody else used your account, " \
            "look through them in the settings and end what is not yours."

  def new
  end

  def create
    email = EmailNormalizer.normalize(params[:email])
    # Only allow reset if email belongs to an active user with verified alias
    user = Alias.by_email(email).includes(:user).map(&:user).compact.uniq.select { |u| u.deleted_at.nil? }.first
    if user
      token, raw = UserToken.issue!(purpose: "reset_password", user: user, email: email, ttl: 30.minutes)
      UserMailer.password_reset(token, raw).deliver_now
    end
    redirect_to new_session_path, notice: "If your email exists, a reset link has been sent."
  end

  def edit
    @raw = params[:token]
    unless UserToken.find_usable(@raw, purpose: "reset_password")
      redirect_to new_password_path, alert: "Invalid or expired token"
    end
  end

  def update
    @raw = params[:token]
    token = UserToken.find_usable(@raw, purpose: "reset_password")
    return redirect_to new_password_path, alert: "Invalid or expired token" unless token

    user = token.user
    updated = false
    User.transaction do
      User.lock_accounts(user)
      raise UserToken::AlreadyConsumed unless user.active?

      user.assign_attributes(password: params[:password], password_confirmation: params[:password_confirmation])
      next unless user.valid?(:password_change)

      token.consume!
      user.save!(validate: false)
      UserToken.end_password_resets!(user)
      updated = true
    end

    if updated
      redirect_to new_session_path, notice: UPDATED
    else
      flash.now[:alert] = user.errors.full_messages.to_sentence.presence || "Could not update password."
      render :edit, status: :unprocessable_content
    end
  rescue UserToken::AlreadyConsumed
    redirect_to new_password_path, alert: "Invalid or expired token"
  end
end
