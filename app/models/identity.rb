class Identity < ApplicationRecord
  REVOKE_URL = "https://oauth2.googleapis.com/revoke"

  belongs_to :user

  encrypts :refresh_token
  encrypts :access_token

  validates :provider, presence: true
  validates :uid, presence: true
  validates :uid, uniqueness: { scope: :provider }

  scope :send_authorized, -> {
    where.not(refresh_token: nil).where(send_revoked_at: nil)
  }
  scope :with_stored_tokens, -> { where.not(refresh_token: nil).or(where.not(access_token: nil)) }
  scope :for_address, ->(email) { where("lower(trim(identities.email)) = lower(trim(?))", email) }
  scope :newest_grant_first, -> { order(Arel.sql("identities.send_authorized_at DESC NULLS LAST, identities.id DESC")) }

  # best effort
  def self.revoke_remotely(refresh_token)
    return if refresh_token.blank?
    OAuth::GoogleHttp.post_form(REVOKE_URL, token: refresh_token)
  rescue StandardError => e
    Rails.logger.warn("Google revoke failed: #{e.class}: #{e.message}")
  end

  def revoke_remotely
    self.class.revoke_remotely(readable_refresh_token)
  end

  # Returns the refresh token to revoke at google. That comes after the commit,
  # so it also works when google does not answer.
  def take_grant!
    with_lock do
      token = readable_refresh_token
      drop_grant!
      token
    end
  end

  # deletes the login and returns the refresh token to revoke, like take_grant!
  def disconnect!
    token = readable_refresh_token
    delete
    token
  end

  # update_all: a normal save decrypts the old tokens, which can fail
  def drop_grant!
    now = Time.current
    self.class.where(id: id).update_all(
      refresh_token: nil, access_token: nil, access_token_expires_at: nil, scopes: nil,
      send_revoked_at: now, updated_at: now
    )
    reload
  end

  # false if somebody replaced the tokens or deleted the login meanwhile
  def drop_unreadable_grant!
    with_lock do
      next false if tokens_readable?
      drop_grant!
      true
    end
  rescue ActiveRecord::RecordNotFound
    false
  end

  private

  def readable_refresh_token
    refresh_token
  rescue ActiveRecord::Encryption::Errors::Decryption
    nil
  end

  def tokens_readable?
    refresh_token
    access_token
    true
  rescue ActiveRecord::Encryption::Errors::Decryption
    false
  end
end
