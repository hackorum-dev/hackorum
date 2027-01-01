class ApplicationController < ActionController::Base
  include CrawlHints
  include AccountAccess
  allow_browser versions: :modern, unless: -> { BotGuard::UaInfo.oversized?(request.user_agent) }

  around_action :track_page_load_time
  rescue_from ActiveRecord::RecordNotFound, with: :render_404
  rescue_from ArgumentError, with: :refuse_null_byte
  helper_method :current_user, :user_signed_in?, :current_admin?, :pending_add_alias_verification?
  helper_method :activity_unread_count, :team_invitation_count, :scalar_param
  before_action :authorize_mini_profiler

  PENDING_VERIFICATION_TOKEN_KEY = :pending_verification_token
  PENDING_PASSWORD_RESET_TOKEN_KEY = :pending_password_reset_token
  RETURN_TO_VERIFY_KEY = :return_to_verify

  private

  # from a parameter that reached the database
  def refuse_null_byte(error)
    raise unless error.message == "string contains null byte"

    render file: Rails.root.join("public", "400.html"), status: :bad_request, layout: false
  end

  # a list or a hash counts as missing
  def scalar_param(key)
    value = params[key]
    value if value.is_a?(String) || value.is_a?(Numeric)
  end

  def page_param(key = :page)
    scalar_param(key).to_i.clamp(1, 1_000_000)
  end

  def render_404
    render file: Rails.root.join("public", "404.html"), status: :not_found, layout: false
  end

  def current_user
    return @current_user if defined?(@current_user)
    @current_user = if request.env.key?("hackorum.bot_guard.user")
      request.env["hackorum.bot_guard.user"]
    else
      User.from_session(session)
    end
  end

  def sign_in(user)
    reset_session
    session[:user_id] = user.id
    session[:auth_fp] = user.session_fingerprint
    confirmed!
    user.update_columns(last_login_at: Time.current)
  end

  def sign_in_and_redirect(user, default_path:, notice:)
    pending_token = session[PENDING_VERIFICATION_TOKEN_KEY]
    usable_add_alias = pending_add_alias_token.present?

    sign_in(user)

    if usable_add_alias && pending_token.is_a?(String)
      session[PENDING_VERIFICATION_TOKEN_KEY] = pending_token
      return redirect_to verification_path
    end

    redirect_to default_path, notice: notice
  end

  def clear_pending_verification_session
    session.delete(PENDING_VERIFICATION_TOKEN_KEY)
    session.delete(RETURN_TO_VERIFY_KEY)
  end

  def clear_pending_password_reset_session
    session.delete(PENDING_PASSWORD_RESET_TOKEN_KEY)
  end

  def active_token_user?(user)
    user.present? && user.verified? && user.deleted_at.nil?
  end

  def pending_add_alias_token
    raw = session[PENDING_VERIFICATION_TOKEN_KEY]
    return nil unless session[RETURN_TO_VERIFY_KEY] && raw.is_a?(String)

    token = UserToken.find_usable(raw, purpose: "add_alias")
    return nil unless token && token.user&.verified? && token.user.deleted_at.nil?

    token
  end

  def pending_add_alias_verification?
    pending_add_alias_token.present?
  end

  def user_signed_in?
    current_user.present?
  end

  def current_admin?
    current_user&.admin?
  end

  def commit_credit_sources = CommitPerson::CREDIT_SOURCES

  def require_authentication
    return redirect_to new_session_path, alert: "Please sign in" unless user_signed_in?

    allow_model_writes
  end

  def allow_model_writes
    WebDatabaseBudget.current&.model_writes = true unless request.get? || request.head?
  end

  def authorize_mini_profiler
    return unless defined?(Rack::MiniProfiler)
    if Rails.env.development?
      Rack::MiniProfiler.authorize_request
    elsif Rails.env.production? && current_admin?
      Rack::MiniProfiler.authorize_request
    end
  end

  def activity_unread_count
    return 0 unless current_user
    @activity_unread_count ||= Activity.where(user: current_user, hidden: false, read_at: nil).count
  end

  def team_invitation_count
    return 0 unless current_user
    @team_invitation_count ||= current_user.team_invitations.count
  end

  def track_page_load_time
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
  ensure
    begin
      duration_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000.0

      unless request.path == "/up" || !(request.format.html? || request.format.turbo_stream?)
        PageLoadStat.insert({
          url: request.path,
          controller: controller_name,
          action: action_name,
          render_time: duration_ms.round(1),
          is_turbo: turbo_frame_request? || request.format.turbo_stream?,
          created_at: Time.current
        })
      end
    rescue StandardError
      # Never let logging break a request
    end
  end
end
