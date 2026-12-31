class OmniauthCallbacksController < ApplicationController
  def google_oauth2
    auth = request.env["omniauth.auth"]
    provider = auth["provider"]
    uid = auth["uid"]
    info = auth["info"] || {}
    email = EmailNormalizer.normalize(info["email"])
    omniauth_params = request.env["omniauth.params"] || {}
    linking = omniauth_params["link"].present?
    sending = omniauth_params["send"].present?

    # omniauth-google-oauth2 leaves email nil when google has not verified it
    return redirect_back_from_google("Google did not provide a verified email.") if email.blank?

    if omniauth_params["confirm"].present?
      return handle_confirmation(provider, uid)
    end

    if sending
      return handle_sending(auth, provider, uid, info, email)
    end

    if linking
      return handle_linking(auth, provider, uid, info, email)
    end

    handle_sign_in(auth, provider, uid, info, email, omniauth_params)
  rescue AccountAccess::Error
    raise
  rescue => e
    Rails.logger.error("OIDC error: #{e.class}: #{e.message}")
    redirect_back_from_google("Something went wrong with Google. Please try again.")
  end

  # the session is not touched, a verification that waits for the sign in stays
  def failure
    message = if params[:message] == "access_denied"
      "Cancelled at Google. Nothing was changed."
    else
      "Google reported an error. Nothing was changed, please try again."
    end
    redirect_back_from_google(message)
  end

  private

  def redirect_back_from_google(alert)
    redirect_to user_signed_in? ? settings_account_path : new_session_path, alert: alert
  end

  def handle_confirmation(provider, uid)
    return redirect_to new_session_path, alert: SESSION_ENDED unless user_signed_in?

    unless current_user.identities.exists?(provider: provider, uid: uid)
      return redirect_to settings_confirmation_path, alert: "That Google login is not connected to your account."
    end

    confirmed!
    redirect_to_confirmed
  end

  def handle_sending(auth, provider, uid, info, email)
    return redirect_to new_session_path, alert: SESSION_ENDED unless user_signed_in?
    return redirect_to settings_account_path, alert: "Not authorized." unless current_user.has_feature?(:email_sending)

    creds = auth["credentials"] || {}
    scopes = creds["scope"].to_s
    if creds["refresh_token"].blank? || scopes.split.exclude?(OAuth::Scopes::GMAIL_SEND)
      return redirect_to settings_account_path,
        alert: "Google did not give the permission to send mail, nothing was changed. " \
               "Authorize sending again and allow it on the page of Google."
    end

    outcome = nil
    EmailClaimLock.with_lock(email, target_user: current_user) do |normalized_email, authorized|
      verify_access!(feature: :email_sending)

      if Alias.claimed_by_other?(normalized_email, current_user)
        outcome = :claimed
        raise ActiveRecord::Rollback
      end

      identity = Identity.find_by(provider: provider, uid: uid)
      if identity && identity.user_id != current_user.id
        outcome = :other_user
        raise ActiveRecord::Rollback
      end
      address_added = !current_user.verified_address?(normalized_email)
      adds_access = identity.nil? || address_added
      verify_access!(confirmed: adds_access)

      status, other_people = ArchivePersonClaim.locked_prepare_self_service!(
        normalized_email,
        exclude_person_id: current_user.person_id
      )
      if status != :ok
        outcome = status
        raise ActiveRecord::Rollback
      end

      allow_change!(adds_access ? :address_change_times : :token_change_times, authorized)
      AccessNotice.new(current_user).sending_authorized(normalized_email, connected: identity.nil?, address_added:)
      current_person = ensure_user_person(current_user)
      other_people.each { |other_person| current_person.absorb!(other_person) }
      verify_or_create_aliases!(current_person, current_user, normalized_email, info["name"])
      UserToken.consume_for_email!(normalized_email)

      # the old tokens may not be readable any more, saving over them would raise
      identity&.drop_grant!
      identity ||= Identity.new(provider: provider, uid: uid)
      identity.assign_attributes(
        user: current_user,
        email: normalized_email,
        access_token: creds["token"],
        refresh_token: creds["refresh_token"],
        access_token_expires_at: (creds["expires_at"] ? Time.at(creds["expires_at"].to_i) : nil),
        scopes: scopes,
        send_authorized_at: Time.current,
        send_revoked_at: nil,
        last_used_at: Time.current
      )
      identity.save!
      outcome = :ok
    end

    case outcome
    when :claimed
      redirect_to settings_account_path, alert: "Email is linked to another account. Delete that account first to release it."
    when :other_user
      redirect_to settings_account_path, alert: "That Google account is linked to another user."
    when :inactive_user_conflict
      redirect_to settings_account_path, alert: ArchivePersonClaim::INACTIVE_USER_CONFLICT_ALERT
    when :guarded_refused
      redirect_to settings_account_path, alert: ArchivePersonClaim::GUARDED_LINK_ALERT
    else
      redirect_to settings_account_path, notice: "Sending authorized."
    end
  end

  def handle_linking(auth, provider, uid, info, email)
    return redirect_to new_session_path, alert: SESSION_ENDED unless user_signed_in?

    outcome = nil
    EmailClaimLock.with_lock(email, target_user: current_user) do |normalized_email, authorized|
      verify_access!

      identity = Identity.find_by(provider: provider, uid: uid)
      if identity
        if identity.user_id != current_user.id
          outcome = :other_user
          raise ActiveRecord::Rollback
        end
        outcome = :already_linked
        raise ActiveRecord::Rollback
      end
      verify_access!(confirmed: true)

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

      allow_change!(:address_change_times, authorized)
      AccessNotice.new(current_user).google_connected(normalized_email, address_added: !current_user.verified_address?(normalized_email))
      current_person = ensure_user_person(current_user)
      other_people.each { |other_person| current_person.absorb!(other_person) }
      verify_or_create_aliases!(current_person, current_user, normalized_email, info["name"])
      UserToken.consume_for_email!(normalized_email)

      Identity.create!(
        user: current_user,
        provider: provider,
        uid: uid,
        email: normalized_email,
        last_used_at: Time.current
      )
      outcome = :ok
    end

    case outcome
    when :other_user
      redirect_to settings_account_path, alert: "That Google account is already linked to another user."
    when :already_linked
      redirect_to settings_account_path, notice: "That Google account is already linked to your account."
    when :claimed
      redirect_to settings_account_path, alert: "Email is linked to another account. Delete that account first to release it."
    when :inactive_user_conflict
      redirect_to settings_account_path, alert: ArchivePersonClaim::INACTIVE_USER_CONFLICT_ALERT
    when :guarded_refused
      redirect_to settings_account_path, alert: ArchivePersonClaim::GUARDED_LINK_ALERT
    else
      redirect_to settings_account_path, notice: "Google account linked."
    end
  end

  def handle_sign_in(auth, provider, uid, info, email, omniauth_params)
    existing_only = omniauth_params["existing_only"].present? || session[RETURN_TO_VERIFY_KEY].present?
    identity = Identity.find_by(provider: provider, uid: uid)

    return sign_in_with(identity) if identity

    if existing_only
      if pending_add_alias_verification?
        return redirect_to new_session_path,
          alert: "No existing account is linked to that Google login. Sign in to the existing account that requested adding this email address, or cancel the pending verification to create a new account."
      end

      clear_pending_verification_session
      return redirect_to new_session_path,
        alert: "Your email verification link is no longer valid. No new account was created; sign in or start again."
    end

    outcome = nil
    EmailClaimLock.with_lock(email) do |normalized_email, authorized|
      identity = Identity.find_by(provider: provider, uid: uid)
      if identity
        outcome = :ok
        next
      end

      # Do not attach to existing users from the login flow.
      if Alias.claimed_by_other?(normalized_email, nil)
        outcome = :claimed
        raise ActiveRecord::Rollback
      end

      status, archive_people = ArchivePersonClaim.locked_prepare_self_service!(normalized_email)
      if status != :ok
        outcome = status
        raise ActiveRecord::Rollback
      end

      authorized.call
      if archive_people.any?
        person = archive_people.first
        archive_people.drop(1).each { |other_person| person.absorb!(other_person) }
      else
        person = Person.create!
      end

      user = User.create!(person_id: person.id, verified_at: Time.current)
      verify_or_create_aliases!(person, user, normalized_email, info["name"])
      UserToken.consume_for_email!(normalized_email)
      identity = Identity.create!(
        user: user,
        provider: provider,
        uid: uid,
        email: normalized_email,
        last_used_at: Time.current
      )
      outcome = :created
    end

    case outcome
    when :claimed
      return redirect_to new_session_path, alert: "That Google account is already associated with an existing user. Link it from Settings instead."
    when :inactive_user_conflict
      return redirect_to new_session_path, alert: ArchivePersonClaim::INACTIVE_USER_CONFLICT_ALERT
    when :guarded_refused
      return redirect_to new_session_path, alert: ArchivePersonClaim::GUARDED_SIGNUP_ALERT
    end

    outcome == :created ? WebDatabaseBudget.authorized { sign_in_with(identity) } : sign_in_with(identity)
  end

  # The account comes first: a session of an older state of it is over when the login is disconnected.
  def sign_in_with(identity)
    user = User.active.find_by(id: identity.user_id)
    unless user && Identity.uncached { Identity.exists?(id: identity.id, user_id: user.id) }
      return redirect_to new_session_path, alert: "That Google login is not connected any more."
    end

    identity.update_columns(last_used_at: Time.current, updated_at: Time.current)
    sign_in_and_redirect(user, default_path: root_path, notice: "Signed in with Google")
  end

  def ensure_user_person(user)
    person = user.person
    if person.nil?
      person = Person.create!
      user.update!(person_id: person.id)
    end
    person
  end

  def verify_or_create_aliases!(person, user, email, name)
    aliases = Alias.by_email(email).where(user_id: [ nil, user.id ])
    if aliases.exists?
      now = Time.current
      aliases.find_each do |al|
        al.update!(user_id: user.id, verified_at: now)
      end
      ArchivePersonClaim.initialize_default_alias_if_nil!(person, email)
    else
      display_name = name.presence || email
      al = Alias.create!(
        person: person,
        user: user,
        name: display_name,
        email: email,
        verified_at: Time.current
      )
      person.update!(default_alias_id: al.id) if person.default_alias_id.nil?
    end
  end
end
