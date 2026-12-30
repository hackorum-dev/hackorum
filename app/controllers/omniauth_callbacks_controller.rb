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
    return redirect_to new_session_path, alert: "Google did not provide a verified email." if email.blank?

    if sending
      return handle_sending(auth, provider, uid, info, email)
    end

    if linking && current_user
      return handle_linking(auth, provider, uid, info, email)
    end

    handle_sign_in(auth, provider, uid, info, email, omniauth_params)
  rescue => e
    Rails.logger.error("OIDC error: #{e.class}: #{e.message}")
    redirect_to new_session_path, alert: "Could not sign in with Google."
  end

  private

  def handle_sending(auth, provider, uid, info, email)
    return redirect_to new_session_path, alert: "Sign in first." unless current_user
    return redirect_to settings_account_path, alert: "Not authorized." unless current_user&.has_feature?(:email_sending)

    outcome = nil
    EmailClaimLock.with_lock(email, target_user: current_user) do |normalized_email|
      if Alias.claimed_by_other?(normalized_email, current_user)
        outcome = :claimed
        raise ActiveRecord::Rollback
      end

      identity = Identity.find_by(provider: provider, uid: uid)
      if identity && identity.user_id != current_user.id
        outcome = :other_user
        raise ActiveRecord::Rollback
      end

      current_person = ensure_user_person(current_user)
      ensure_alias_verified(current_person, current_user, normalized_email, info["name"])
      UserToken.consume_for_email!(normalized_email)

      identity ||= Identity.new(provider: provider, uid: uid)
      creds = auth["credentials"] || {}
      identity.assign_attributes(
        user: current_user,
        email: normalized_email,
        raw_info: scrub_credentials(auth).to_json,
        access_token: creds["token"],
        refresh_token: creds["refresh_token"],
        access_token_expires_at: (creds["expires_at"] ? Time.at(creds["expires_at"].to_i) : nil),
        scopes: OAuth::Scopes::SEND,
        send_authorized_at: Time.current,
        send_revoked_at: nil,
        last_send_error: nil,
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
    else
      redirect_to settings_account_path, notice: "Sending authorized."
    end
  end

  def handle_linking(auth, provider, uid, info, email)
    outcome = nil
    EmailClaimLock.with_lock(email, target_user: current_user) do |normalized_email|
      identity = Identity.find_by(provider: provider, uid: uid)
      if identity
        if identity.user_id != current_user.id
          outcome = :other_user
          raise ActiveRecord::Rollback
        end
        outcome = :already_linked
        raise ActiveRecord::Rollback
      end

      if Alias.claimed_by_other?(normalized_email, current_user)
        outcome = :claimed
        raise ActiveRecord::Rollback
      end

      current_person = ensure_user_person(current_user)
      ensure_alias_verified(current_person, current_user, normalized_email, info["name"])
      UserToken.consume_for_email!(normalized_email)

      Identity.create!(
        user: current_user,
        provider: provider,
        uid: uid,
        email: normalized_email,
        raw_info: scrub_credentials(auth).to_json,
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
    else
      redirect_to settings_account_path, notice: "Google account linked."
    end
  end

  def handle_sign_in(auth, provider, uid, info, email, omniauth_params)
    existing_only = omniauth_params["existing_only"].present? || session[RETURN_TO_VERIFY_KEY].present?
    identity = Identity.find_by(provider: provider, uid: uid)

    if identity
      identity.update!(last_used_at: Time.current)
      return sign_in_and_redirect(identity.user, default_path: root_path, notice: "Signed in with Google")
    end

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
    EmailClaimLock.with_lock(email) do |normalized_email|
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

      person = Person.find_or_create_by_email(normalized_email)
      user = User.create!(person_id: person.id, verified_at: Time.current)
      ensure_alias_verified(person, user, normalized_email, info["name"])
      UserToken.consume_for_email!(normalized_email)
      identity = Identity.create!(
        user: user,
        provider: provider,
        uid: uid,
        email: normalized_email,
        raw_info: scrub_credentials(auth).to_json,
        last_used_at: Time.current
      )
      outcome = :ok
    end

    if outcome == :claimed
      return redirect_to new_session_path, alert: "That Google account is already associated with an existing user. Link it from Settings instead."
    end

    identity.update!(last_used_at: Time.current)
    sign_in_and_redirect(identity.user, default_path: root_path, notice: "Signed in with Google")
  end

  def ensure_user_person(user)
    person = user.person
    if person.nil?
      person = Person.create!
      user.update!(person_id: person.id)
    end
    person
  end

  def ensure_alias_verified(person, user, email, name)
    aliases = Alias.by_email(email).where(user_id: [ nil, user.id ])
    if aliases.exists?
      aliases.find_each do |al|
        person.attach_alias!(al, user: user)
        al.update_columns(verified_at: Time.current)
      end
      if person.default_alias_id.nil?
        primary = aliases.find_by(primary_alias: true) || aliases.first
        person.update!(default_alias_id: primary.id) if primary
      end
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

  def scrub_credentials(auth)
    scrubbed = auth.deep_dup
    scrubbed["credentials"] = nil if scrubbed["credentials"]
    scrubbed
  end
end
