class VerificationsController < ApplicationController
  INVALID_LINK_ALERT = "Invalid or expired verification link."
  LEGACY_REGISTER_ALERT = "This registration link was created with an older signup flow and can no longer be used. Please register again."
  SIGN_IN_FOR_ADD_ALIAS_NOTICE = "Please sign in to the existing account that requested adding this email address."
  DIFFERENT_USER_ALERT = "This verification link belongs to a different user."
  EMAIL_CLAIMED_REGISTER_ALERT = "This email is already claimed. Please sign in."
  EMAIL_CLAIMED_ADD_ALIAS_ALERT = "Email is linked to another account. Delete that account first to release it."

  before_action :set_verification_security_headers
  rate_limit to: 10, within: 3.minutes, only: :create, name: "verify_create",
    with: -> { redirect_to root_path, alert: "Too many attempts. Try again later." }

  # GET /verify?token=... or GET /verify
  def show
    if params.key?(:token)
      return accept_query_token
    end

    raw = session[PENDING_VERIFICATION_TOKEN_KEY].is_a?(String) ? session[PENDING_VERIFICATION_TOKEN_KEY] : nil
    token = raw.present? ? UserToken.find_usable(raw) : nil
    unless token
      clear_pending_verification_session
      return redirect_to root_path, alert: INVALID_LINK_ALERT
    end

    case token.purpose
    when "register"
      show_register(token, raw)
    when "add_alias"
      show_add_alias(token, raw)
    else
      clear_pending_verification_session
      redirect_to root_path, alert: "Invalid token purpose"
    end
  end

  # POST /verify
  def create
    raw = string_param(:token)
    token = raw.present? ? UserToken.find_usable(raw) : nil
    unless token
      clear_pending_verification_session
      return redirect_to root_path, alert: INVALID_LINK_ALERT
    end

    case token.purpose
    when "register"
      if token.user_id.present?
        clear_pending_verification_session
        return redirect_to new_registration_path, alert: LEGACY_REGISTER_ALERT
      end
      complete_register(token, raw)
    when "add_alias"
      complete_add_alias(token, raw)
    else
      clear_pending_verification_session
      redirect_to root_path, alert: "Invalid token purpose"
    end
  end

  # DELETE /verify
  def destroy
    clear_pending_verification_session
    redirect_to new_session_path, notice: "Pending email verification cancelled."
  end

  private

  # also here, the path in the middleware does not match /verify.html or //verify
  def set_verification_security_headers
    response.headers["Cache-Control"] = "no-store"
    response.headers["Referrer-Policy"] = VerificationSecurityHeaders.referrer_policy(request.query_string)
  end

  def string_param(key)
    val = params[key]
    val.is_a?(String) ? val : nil
  end

  def accept_query_token
    raw = string_param(:token)
    token = raw.present? ? UserToken.find_usable(raw) : nil
    unless token
      clear_pending_verification_session
      return redirect_to root_path, alert: INVALID_LINK_ALERT
    end

    case token.purpose
    when "reset_password"
      clear_pending_verification_session
      unless token.password_reset_allowed?
        return redirect_to root_path, alert: INVALID_LINK_ALERT
      end
      session[PENDING_PASSWORD_RESET_TOKEN_KEY] = raw
      redirect_to edit_password_path
    when "register"
      clear_pending_verification_session
      if token.user_id.present?
        return redirect_to new_registration_path, alert: LEGACY_REGISTER_ALERT
      end
      session[PENDING_VERIFICATION_TOKEN_KEY] = raw
      redirect_to verification_path
    when "add_alias"
      clear_pending_verification_session
      unless active_token_user?(token.user)
        return redirect_to root_path, alert: INVALID_LINK_ALERT
      end
      session[PENDING_VERIFICATION_TOKEN_KEY] = raw
      redirect_to verification_path
    else
      clear_pending_verification_session
      redirect_to root_path, alert: "Invalid token purpose"
    end
  end

  def show_register(token, raw)
    if token.user_id.present?
      clear_pending_verification_session
      return redirect_to new_registration_path, alert: LEGACY_REGISTER_ALERT
    end

    if Alias.claimed_by_other?(token.email, nil)
      clear_pending_verification_session
      return redirect_to new_session_path, alert: EMAIL_CLAIMED_REGISTER_ALERT
    end

    case ArchivePersonClaim.read_only_check(token.email)
    when :inactive_user_conflict
      clear_pending_verification_session
      return redirect_to new_registration_path, alert: ArchivePersonClaim::INACTIVE_USER_CONFLICT_ALERT
    when :guarded_refused
      clear_pending_verification_session
      return redirect_to new_registration_path, alert: ArchivePersonClaim::GUARDED_SIGNUP_ALERT
    end

    prepare_register_form(token, raw)
    render :register
  end

  def show_add_alias(token, raw)
    user = token.user
    unless active_token_user?(user)
      clear_pending_verification_session
      return redirect_to root_path, alert: INVALID_LINK_ALERT
    end

    unless user_signed_in?
      session[PENDING_VERIFICATION_TOKEN_KEY] = raw
      session[RETURN_TO_VERIFY_KEY] = true
      return redirect_to new_session_path, notice: SIGN_IN_FOR_ADD_ALIAS_NOTICE
    end

    if current_user.id != user.id
      clear_pending_verification_session
      return redirect_to settings_account_path, alert: DIFFERENT_USER_ALERT
    end

    if Alias.claimed_by_other?(token.email, current_user)
      clear_pending_verification_session
      return redirect_to settings_account_path, alert: EMAIL_CLAIMED_ADD_ALIAS_ALERT
    end

    case ArchivePersonClaim.read_only_check(token.email, exclude_person_id: current_user.person_id)
    when :inactive_user_conflict
      clear_pending_verification_session
      return redirect_to settings_account_path, alert: ArchivePersonClaim::INACTIVE_USER_CONFLICT_ALERT
    when :guarded_refused
      clear_pending_verification_session
      return redirect_to settings_account_path, alert: ArchivePersonClaim::GUARDED_LINK_ALERT
    end

    metadata = parse_metadata(token)
    @raw = raw
    @email = token.email
    @display_name = metadata["name"].presence
    @account_label = account_label_for(current_user)
    render :add_alias
  end

  def complete_register(token, raw)
    username = string_param(:username)
    name = string_param(:name)
    password = string_param(:password)
    password_confirmation = string_param(:password_confirmation).to_s

    outcome = nil
    EmailClaimLock.with_lock(token.email) do |normalized_email, authorized|
      if Alias.claimed_by_other?(normalized_email, nil)
        outcome = :claimed
        raise ActiveRecord::Rollback
      end

      status, archive_people = ArchivePersonClaim.locked_prepare_self_service!(normalized_email)
      if status != :ok
        outcome = status
        raise ActiveRecord::Rollback
      end

      token.consume!
      authorized.call
      cleanup_legacy_unverified_for_email!(normalized_email)
      UserToken.consume_for_email!(normalized_email)

      if archive_people.any?
        person = archive_people.first
        archive_people.drop(1).each { |other_person| person.absorb!(other_person) }
      else
        person = Person.create!
      end

      user = User.new(
        person: person,
        username: username,
        password: password,
        password_confirmation: password_confirmation,
        verified_at: Time.current
      )
      user.save!(context: :registration)

      existing_aliases = Alias.by_email(normalized_email)
      if existing_aliases.exists?
        now = Time.current
        existing_aliases.find_each do |al|
          al.update!(user_id: user.id, verified_at: now)
        end
        ArchivePersonClaim.initialize_default_alias_if_nil!(person, normalized_email)
      else
        display_name = name.presence || normalized_email
        al = Alias.create!(person: person, user: user, name: display_name, email: normalized_email, verified_at: Time.current)
        person.update!(default_alias_id: al.id) if person.default_alias_id.nil?
      end

      outcome = :ok
    end

    case outcome
    when :claimed
      clear_pending_verification_session
      return redirect_to new_session_path, alert: EMAIL_CLAIMED_REGISTER_ALERT
    when :inactive_user_conflict
      clear_pending_verification_session
      return redirect_to new_registration_path, alert: ArchivePersonClaim::INACTIVE_USER_CONFLICT_ALERT
    when :guarded_refused
      clear_pending_verification_session
      return redirect_to new_registration_path, alert: ArchivePersonClaim::GUARDED_SIGNUP_ALERT
    end

    clear_pending_verification_session
    redirect_to new_session_path, notice: "Registration complete. Please sign in."
  rescue UserToken::AlreadyConsumed
    clear_pending_verification_session
    redirect_to root_path, alert: INVALID_LINK_ALERT
  rescue ActiveRecord::RecordInvalid => e
    prepare_register_form(token, raw, username: username, name: name)
    flash.now[:alert] = e.record.errors.full_messages.to_sentence.presence || "Could not complete registration."
    render :register, status: :unprocessable_content
  rescue ActiveRecord::RecordNotUnique => e
    prepare_register_form(token, raw, username: username, name: name)
    flash.now[:alert] = if e.message.include?("index_aliases_")
      "Could not complete registration due to a concurrent update. Please try again."
    else
      "Username is already taken."
    end
    render :register, status: :unprocessable_content
  rescue ActiveRecord::Deadlocked
    Rails.logger.warn("Registration verification deadlocked for token #{token.id}")
    prepare_register_form(token, raw, username: username, name: name)
    flash.now[:alert] = "Could not complete registration due to a concurrent update. Please try again."
    render :register, status: :unprocessable_content
  end

  def complete_add_alias(token, raw)
    user = token.user
    unless active_token_user?(user)
      clear_pending_verification_session
      return redirect_to root_path, alert: INVALID_LINK_ALERT
    end

    unless user_signed_in?
      session[PENDING_VERIFICATION_TOKEN_KEY] = raw
      session[RETURN_TO_VERIFY_KEY] = true
      return redirect_to new_session_path, notice: SIGN_IN_FOR_ADD_ALIAS_NOTICE
    end

    if current_user.id != user.id
      clear_pending_verification_session
      return redirect_to settings_account_path, alert: DIFFERENT_USER_ALERT
    end

    metadata = parse_metadata(token)
    name = metadata["name"].presence

    outcome = nil
    EmailClaimLock.with_lock(token.email, target_user: current_user) do |normalized_email, authorized|
      verify_access!

      if Alias.claimed_by_other?(normalized_email, current_user)
        outcome = :claimed
        raise ActiveRecord::Rollback
      end

      status, other_people = ArchivePersonClaim.locked_prepare_self_service!(
        normalized_email,
        exclude_person_id: current_user.person_id
      )
      if status != :ok
        outcome = status
        raise ActiveRecord::Rollback
      end

      token.consume!
      if current_user.verified_address?(normalized_email)
        authorized.call
      else
        allow_change!(:address_change_times, authorized)
        AccessNotice.new(current_user).address_added(normalized_email)
      end
      UserToken.consume_for_email!(normalized_email)

      person = current_user.person || Person.create!
      current_user.update!(person_id: person.id) if current_user.person_id.nil?

      other_people.each { |other_person| person.absorb!(other_person) }

      aliases = Alias.by_email(normalized_email)
      if aliases.exists?
        now = Time.current
        aliases.find_each do |al|
          al.update!(user_id: current_user.id, verified_at: now)
        end
        if name.present? && !aliases.where(name: name).exists?
          Alias.create!(person: person, user: current_user, name: name, email: normalized_email, verified_at: now)
        end
        ArchivePersonClaim.initialize_default_alias_if_nil!(person, normalized_email)
      else
        al = Alias.create!(person: person, user: current_user, name: name, email: normalized_email, verified_at: Time.current)
        person.update!(default_alias_id: al.id) if person.default_alias_id.nil?
      end

      outcome = :ok
    end

    case outcome
    when :claimed
      clear_pending_verification_session
      return redirect_to settings_account_path, alert: EMAIL_CLAIMED_ADD_ALIAS_ALERT
    when :inactive_user_conflict
      clear_pending_verification_session
      return redirect_to settings_account_path, alert: ArchivePersonClaim::INACTIVE_USER_CONFLICT_ALERT
    when :guarded_refused
      clear_pending_verification_session
      return redirect_to settings_account_path, alert: ArchivePersonClaim::GUARDED_LINK_ALERT
    end

    clear_pending_verification_session
    redirect_to settings_account_path, notice: "Email added and verified."
  rescue AccountAccess::Refused => e
    redirect_to settings_account_path, alert: "#{e.message} The link in the mail can still be used."
  rescue UserToken::AlreadyConsumed
    clear_pending_verification_session
    redirect_to root_path, alert: INVALID_LINK_ALERT
  rescue ActiveRecord::RecordInvalid => e
    Rails.logger.warn("Email verification failed for token #{token.id}: #{e.message}")
    redirect_to settings_account_path, alert: "Could not add email: #{e.record.errors.full_messages.to_sentence}"
  rescue ActiveRecord::RecordNotUnique
    Rails.logger.warn("Email verification hit unique constraint for token #{token.id}")
    prepare_add_alias_form(token, raw, name)
    flash.now[:alert] = "Could not add email due to a concurrent update. Please try again."
    render :add_alias, status: :unprocessable_content
  rescue ActiveRecord::Deadlocked
    Rails.logger.warn("Email verification deadlocked for token #{token.id}")
    prepare_add_alias_form(token, raw, name)
    flash.now[:alert] = "Could not add email due to a concurrent update. Please try again."
    render :add_alias, status: :unprocessable_content
  end

  def cleanup_legacy_unverified_for_email!(email)
    legacy_user_ids = UserToken.where(purpose: "register").for_email(email)
                               .where.not(user_id: nil).distinct.pluck(:user_id)
    return if legacy_user_ids.empty?

    User.unverified.where(id: legacy_user_ids, deleted_at: nil).find_each do |old_user|
      next if old_user.aliases.exists?

      placeholder = old_user.person
      UserToken.where(user_id: old_user.id).delete_all
      old_user.destroy!
      if placeholder && !placeholder.aliases.exists? && !User.where(person_id: placeholder.id).exists?
        placeholder.destroy!
      end
    end
  end

  def prepare_add_alias_form(token, raw, display_name)
    @raw = raw
    @email = token.email
    @display_name = display_name
    @account_label = account_label_for(current_user)
  end

  def prepare_register_form(token, raw, username: nil, name: nil)
    @raw = raw
    @email = token.email
    @needs_display_name = !Alias.by_email(token.email).exists?
    @username = username
    @name = name
  end

  def parse_metadata(token)
    JSON.parse(token.metadata || "{}")
  rescue JSON::ParserError
    {}
  end

  def account_label_for(user)
    user.username.presence || user.primary_alias&.email.presence || "account ##{user.id}"
  end
end
