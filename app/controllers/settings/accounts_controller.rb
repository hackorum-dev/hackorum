# frozen_string_literal: true

module Settings
  class AccountsController < Settings::BaseController
    def show
      @aliases = current_user.person&.aliases&.order(
        Arel.sql("CASE WHEN sender_count = 0 THEN 1 ELSE 0 END"),
        :email
      ) || []
      @identities = current_user.identities.order(:provider, :email, :uid)
      @send_identities = current_user.identities.with_stored_tokens.newest_grant_first
      @default_alias_id = current_user.person&.default_alias_id

      # Preload mention counts (CC/TO) for all aliases
      alias_ids = @aliases.map(&:id)
      @names_in_drafts = OutgoingDraft.where(sender_alias_id: alias_ids).distinct.pluck(:sender_alias_id).to_set
      # address => its verified names
      @verified = @aliases.select { |al| al.user_id == current_user.id && al.verified_at }.group_by { |al| al.email.strip.downcase }
      @mention_counts = alias_ids.any? ? Mention.where(alias_id: alias_ids).group(:alias_id).count : {}
    end

    private

    def active_settings_section
      :account
    end
  end
end
