class PasswordsController < ApplicationController
  INVALID_TOKEN_ALERT = "Invalid or expired token"

  before_action :set_password_reset_security_headers, only: [ :edit, :update ]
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
    if request.query_string.present?
      if params.key?(:token)
        raw = params[:token]
        if UserToken.find_password_reset(raw)
          session[PENDING_PASSWORD_RESET_TOKEN_KEY] = raw
          return redirect_to edit_password_path
        end
      elsif UserToken.find_password_reset(session[PENDING_PASSWORD_RESET_TOKEN_KEY])
        return redirect_to edit_password_path
      end

      clear_pending_password_reset_session
      return redirect_to new_password_path, alert: INVALID_TOKEN_ALERT
    end

    @raw = session[PENDING_PASSWORD_RESET_TOKEN_KEY]
    unless UserToken.find_password_reset(@raw)
      clear_pending_password_reset_session
      redirect_to new_password_path, alert: INVALID_TOKEN_ALERT
    end
  end

  def update
    @raw = request.request_parameters[:token]
    token = UserToken.find_password_reset(@raw)
    unless token
      clear_pending_password_reset_session
      return redirect_to new_password_path, alert: INVALID_TOKEN_ALERT
    end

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
      clear_pending_password_reset_session
      redirect_to new_session_path, notice: UPDATED
    else
      flash.now[:alert] = user.errors.full_messages.to_sentence.presence || "Could not update password."
      render :edit, status: :unprocessable_content
    end
  rescue UserToken::AlreadyConsumed
    clear_pending_password_reset_session
    redirect_to new_password_path, alert: INVALID_TOKEN_ALERT
  end

  private

  def set_password_reset_security_headers
    response.headers["Cache-Control"] = "no-store"
    response.headers["Referrer-Policy"] = if action_name == "edit"
      VerificationSecurityHeaders.referrer_policy(request.query_string)
    else
      "same-origin"
    end
  end

  # the answer is the same when the mail fails
  def send_link(token, raw)
    UserMailer.password_reset(token, raw).deliver_now
  rescue StandardError => e
    Rails.logger.error("Password reset mail failed: #{e.class}")
    token.delete
  end
end
