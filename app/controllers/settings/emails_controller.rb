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
      user_has_verified = current_user.aliases.by_email(email).where.not(verified_at: nil).exists?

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
          Alias.create!(person: current_user.person, user: current_user, name: name, email: email, verified_at: Time.current)
        end
        return redirect_to settings_account_path, notice: "Alias added."
      end

      # Case 3: Email exists in DB but not associated with user - send verification
      metadata = { name: name }.to_json if name.present?
      token, raw = change_access do |authorized|
        authorized.call
        UserToken.issue!(purpose: "add_alias", user: current_user, email: email, ttl: 1.hour, metadata: metadata)
      end
      WebDatabaseBudget.authorized { UserMailer.verification_email(token, raw).deliver_now }
      redirect_to settings_account_path, notice: "Verification email sent."
    end

    def destroy
      al = current_user.person.aliases.find(params[:id])

      if current_user.person&.default_alias_id == al.id
        return redirect_to settings_account_path, alert: "Cannot remove primary alias."
      end

      mention_count = Mention.where(alias_id: al.id).count
      if al.sender_count > 0 || mention_count > 0
        return redirect_to settings_account_path, alert: "Cannot remove alias with message history."
      end

      change_access do |authorized|
        authorized.call
        al.destroy!
      end
      redirect_to settings_account_path, notice: "Alias removed."
    end

    def primary
      al = current_user.person.aliases.find(params[:id])
      change_access do |authorized|
        authorized.call
        current_user.person&.update!(default_alias_id: al.id)
      end
      redirect_to settings_account_path, notice: "Primary email updated."
    end
  end
end
