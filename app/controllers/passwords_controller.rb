class PasswordsController < ApplicationController
  # against asking for many addresses, UserToken limits the links of one address
  rate_limit to: 20, within: 1.hour, only: :create, name: "create", by: -> { BotGuard.ip_bucket(request.remote_ip) },
    with: -> { redirect_to new_password_path, alert: "Too many requests. Try again later." }
  rate_limit to: 10, within: 3.minutes, only: :update, name: "update",
    with: -> { redirect_to new_password_path, alert: "Too many attempts. Try again later." }

  UPDATED = "Password updated, please sign in. All browsers were signed out. API tokens, reviewer tokens, " \
            "Google logins, email addresses and the mailbox password still work. If somebody else used your account, " \
            "look through them in the settings and end what is not yours."

  def new
  end

  def create
    token, raw = UserToken.issue_password_reset!(params[:email])
    send_link(token, raw) if token
    redirect_to new_session_path, notice: "If your email exists, a reset link has been sent."
  end

  def edit
    @raw = params[:token].to_s
    unless UserToken.find_password_reset(@raw)
      redirect_to new_password_path, alert: "Invalid or expired token"
    end
  end

  def update
    @raw = params[:token].to_s
    token = UserToken.find_password_reset(@raw)
    return redirect_to new_password_path, alert: "Invalid or expired token" unless token

    user = token.user
    updated = false
    User.transaction do
      User.lock_accounts(user)
      raise UserToken::AlreadyConsumed unless token.password_reset_allowed?

      user.assign_attributes(password: params[:password], password_confirmation: params[:password_confirmation])
      next unless user.valid?(:password_change)

      token.consume!
      AccessNotice.new(user).password_reset(token.email)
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

  private

  # the answer is the same when the mail fails
  def send_link(token, raw)
    UserMailer.password_reset(token, raw).deliver_now
  rescue StandardError => e
    Rails.logger.error("Password reset mail failed: #{e.class}")
    token.delete
  end
end
