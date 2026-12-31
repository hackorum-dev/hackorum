class UserToken < ApplicationRecord
  class AlreadyConsumed < StandardError; end

  PURPOSES = %w[register add_alias reset_password].freeze
  REGISTER_TTL = 24.hours
  ADD_ALIAS_TTL = 1.hour

  belongs_to :user, optional: true

  validates :purpose, inclusion: { in: PURPOSES }
  validates :token_digest, presence: true
  validates :expires_at, presence: true

  scope :unconsumed, -> { where(consumed_at: nil) }
  scope :for_email, ->(email) { where("lower(trim(email)) = lower(trim(?))", email) }

  def consumed?
    consumed_at.present?
  end

  def expired?
    Time.current >= expires_at
  end

  # Atomic; call inside the transaction doing the token's action so a failure keeps it usable.
  def consume!
    now = Time.current
    claimed = self.class.unconsumed.where(id: id).where("expires_at > ?", now)
                        .update_all(consumed_at: now, updated_at: now)
    raise AlreadyConsumed if claimed.zero?
    self.consumed_at = now
  end

  def self.consume_for_email!(email)
    now = Time.current
    unconsumed.where(purpose: %w[register add_alias]).for_email(email)
              .update_all(consumed_at: now, updated_at: now)
  end

  # all open links of the account to an address
  def self.end_links!(user, email)
    now = Time.current
    unconsumed.where(user: user).for_email(email).update_all(consumed_at: now, updated_at: now)
  end

  def self.end_password_resets!(user)
    now = Time.current
    unconsumed.where(purpose: "reset_password", user: user).update_all(consumed_at: now, updated_at: now)
  end

  def self.issue!(purpose:, email: nil, user: nil, ttl: 1.hour, metadata: nil)
    raw = SecureRandom.urlsafe_base64(32)
    digest = digest(raw)
    record = create!(
      user: user,
      email: email,
      purpose: purpose,
      token_digest: digest,
      expires_at: Time.current + ttl,
      metadata: metadata
    )
    [ record, raw ]
  end

  def self.find_usable(raw, purpose: nil)
    return nil if raw.blank?
    record = find_by(token_digest: digest(raw))
    return nil unless record
    return nil if purpose && record.purpose != purpose
    return nil if record.expired? || record.consumed?
    record
  end

  def self.consume!(raw, purpose: nil)
    record = find_usable(raw, purpose: purpose)
    record&.consume!
    record
  rescue AlreadyConsumed
    nil
  end

  def self.digest(raw)
    OpenSSL::Digest::SHA256.hexdigest(raw)
  end

  def self.cleanup_expired!(older_than: 1.day)
    where("expires_at < ? OR consumed_at < ?", older_than.ago, older_than.ago).delete_all
  end
end
