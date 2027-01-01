# frozen_string_literal: true

module Settings
  class EmailsController < Settings::BaseController
    rate_limit to: 10, within: 1.hour, only: :create,
      with: -> { redirect_to settings_account_path, alert: "Too many requests. Try again later." }

    def create
      email = EmailNormalizer.normalize(params[:email])
      unless email&.match?(URI::MailTo::EMAIL_REGEXP)
        return redirect_to settings_account_path, alert: "A valid email is required."
      end
      name = params[:name].presence

      if Alias.claimed_by_other?(email, current_user)
        return redirect_to settings_account_path, alert: "Email is linked to another account. Delete that account first to release it."
      end

      case ArchivePersonClaim.read_only_check(email, exclude_person_id: current_user.person_id)
      when :inactive_user_conflict
        return redirect_to settings_account_path, alert: ArchivePersonClaim::INACTIVE_USER_CONFLICT_ALERT
      when :guarded_refused
        return redirect_to settings_account_path, alert: ArchivePersonClaim::GUARDED_LINK_ALERT
      end

      existing_in_db = Alias.by_email(email)
      user_has_verified = current_user.verified_address?(email)

      # Case 1: No aliases exist in DB for this email - require a name
      if !existing_in_db.exists? && name.blank?
        return redirect_to settings_account_path, alert: "Please provide a display name for this new email address."
      end

      # Case 2: User already has verified alias with this email - require a name to create a new alias
      if user_has_verified
        if name.blank?
          return redirect_to settings_account_path, alert: "This email is already verified. Please provide a display name to add a new alias."
        end
        change_access do |authorized|
          authorized.call
          new_alias = Alias.new(person: current_user.person, user: current_user, name: name, email: email, verified_at: Time.current)
          raise AccountAccess::Refused, new_alias.errors.full_messages.to_sentence unless new_alias.save
        end
        return redirect_to settings_account_path, notice: "Alias added."
      end

      # Case 3: Email exists in DB but not associated with user - send verification
      metadata = { name: name }.to_json if name.present?
      token, raw = change_access(confirmed: true) do |authorized|
        authorized.call
        UserToken.issue!(purpose: "add_alias", user: current_user, email: email, ttl: 1.hour, metadata: metadata)
      end
      WebDatabaseBudget.authorized { UserMailer.verification_email(token, raw).deliver_now }
      redirect_to settings_account_path, notice: "Verification email sent."
    end

    # one name, the address stays
    def destroy
      change_access do |authorized|
        al = current_user.person.aliases.find(params[:id])
        check_name!(al)
        authorized.call
        al.destroy!
      end
      redirect_to settings_account_path, notice: "Alias removed."
    end

    def address
      email = current_user.person.aliases.find(params[:id]).email
      result = nil
      EmailClaimLock.with_lock(email, target_user: current_user) do |normalized_email, authorized|
        verify_access!(confirmed: true)
        removal = AddressRemoval.new(current_user, normalized_email)
        removal.check!
        authorized.call
        notice = AccessNotice.new(current_user)
        result = removal.call
        notice.address_removed(result.email, new_primary: result.new_primary)
      end
      renew_session
      result.refresh_tokens.each { |token| Identity.revoke_remotely(token) }
      redirect_to settings_account_path, notice: removed_notice(result)
    rescue AddressRemoval::Refused => e
      alert = e.message
      alert = { text: alert, label: "Open the draft", path: draft_path(e.draft) } if e.draft
      redirect_to settings_account_path, alert: alert
    end

    def primary
      change_access do |authorized|
        person = current_user.person.lock!
        al = person.aliases.find(params[:id])
        if al.same_address?(person.default_alias)
          authorized.call
        else
          verify_access!(confirmed: true)
          allow_change!(:address_change_times, authorized)
          AccessNotice.new(current_user).primary_changed(person.default_alias, al)
        end
        person.update!(default_alias_id: al.id)
      end
      redirect_to settings_account_path, notice: "Primary email updated."
    end

    private

    def check_name!(al)
      raise AccountAccess::Refused, "Cannot remove primary alias." if current_user.person.default_alias_id == al.id
      raise AccountAccess::Refused, "Cannot remove a name that a message, mention or draft uses." if al.in_use?
      return unless current_user.verified_address?(al.email)
      return if current_user.aliases.verified.by_email(al.email).where.not(id: al.id).exists?

      raise AccountAccess::Refused, "This is the only name of a verified address, remove the address instead."
    end

    def removed_notice(result)
      parts = [ "#{result.email} was removed, you are signed out everywhere else." ]
      parts << "Your primary address is #{result.new_primary.email} now." if result.new_primary
      parts << "The Google login with this address is still connected." if result.google_login
      parts.join(" ")
    end
  end
end
