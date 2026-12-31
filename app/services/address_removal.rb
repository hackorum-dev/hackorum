# frozen_string_literal: true

# Takes a verified address away from an account, with all of its names.
# Runs in EmailClaimLock with the account as the target.
class AddressRemoval
  class Refused < StandardError
    attr_reader :draft

    def initialize(message, draft: nil)
      @draft = draft
      super(message)
    end
  end

  # refresh_tokens: to revoke after the commit
  Result = Struct.new(:email, :refresh_tokens, :new_primary, :google_login, keyword_init: true)

  def initialize(user, email)
    @user = user
    @email = email
  end

  def check!
    raise Refused, "#{email} is not a verified address of your account." unless user.verified_address?(email)
    unless user.oldest_verified_alias(except: email)
      raise Refused, "This is the last verified address of your account. Add another one first."
    end

    draft = user.outgoing_drafts.where.not(status: OutgoingDraft::STATUS_SENT).where(sender_alias_id: names).order(:id).last
    raise Refused.new("An unsent draft uses this address. Send or delete it first.", draft: draft) if draft
    return if user.sign_in_way_left?(without_address: email)

    raise Refused, "Your account would have no way to sign in any more. Set a password or connect a Google login first."
  end

  def call
    Result.new(email: email, new_primary: replace_primary, refresh_tokens: drop_grants,
               google_login: user.identities.for_address(email).exists?).tap do
      UserToken.end_links!(user, email)
      names.find_each(&:release!)
      user.end_sessions!
    end
  end

  private

  attr_reader :user, :email

  def names
    Alias.by_email(email).where(user_id: user.id).or(Alias.by_email(email).where(person_id: user.person_id))
  end

  def replace_primary
    person = user.person
    return unless person.default_alias_id && names.exists?(id: person.default_alias_id)

    user.oldest_verified_alias(except: email).tap { |al| person.update!(default_alias_id: al.id) }
  end

  def drop_grants
    user.identities.for_address(email).with_stored_tokens.order(:id).filter_map(&:take_grant!)
  end
end
