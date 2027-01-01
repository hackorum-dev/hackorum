class User < ApplicationRecord
  has_secure_password validations: false

  belongs_to :person, optional: true, inverse_of: :user
  has_many :aliases
  has_many :topics, through: :aliases
  has_many :messages, through: :aliases
  has_many :identities
  has_many :team_members
  has_many :teams, through: :team_members
  has_many :team_invitations
  has_many :notes, foreign_key: :author_id
  has_many :note_edits, foreign_key: :editor_id
  has_many :activities
  has_many :topic_stars, dependent: :destroy
  has_many :starred_topics, through: :topic_stars, source: :topic
  has_many :saved_searches
  has_many :saved_search_preferences
  has_one :default_saved_search_preference, -> { where(default: true) }, class_name: "SavedSearchPreference"
  has_many :outgoing_drafts, dependent: :destroy
  has_many :user_features, dependent: :destroy
  has_many :api_tokens, dependent: :destroy
  has_many :agentic_reviewers, dependent: :destroy
  has_one :mailbox, dependent: :destroy

  enum :mention_restriction, { anyone: "anyone", teammates_only: "teammates_only" }, default: :anyone, validate: true

  UNVERIFIED_TTL = 3.days
  BOT_USERNAMES = [ Triage::BOT_USERNAME, Classify::BOT_USERNAME ].freeze

  def bot?
    BOT_USERNAMES.include?(username)
  end

  scope :verified, -> { where.not(verified_at: nil) }
  scope :unverified, -> { where(verified_at: nil) }
  scope :active, -> { verified.where(deleted_at: nil) }

  scope :matching, ->(query) {
    like = "%#{ActiveRecord::Base.sanitize_sql_like(query.to_s.strip)}%"
    where(
      "users.username ILIKE :q OR EXISTS (" \
      "SELECT 1 FROM aliases WHERE aliases.person_id = users.person_id " \
      "AND (aliases.email ILIKE :q OR aliases.name ILIKE :q))",
      q: like
    )
  }

  def primary_alias
    person&.default_alias
  end

  def sender_alias_for(email)
    normalized = email.to_s.downcase.strip
    primary    = primary_alias
    if primary && primary.user_id == id && primary.email.to_s.downcase.strip == normalized
      return primary
    end

    aliases.by_email(email)
           .order(Arel.sql("CASE WHEN name = 'Noname' THEN 1 ELSE 0 END"))
           .order(sender_count: :desc)
           .order(:created_at)
           .first
  end

  def verified_address?(email)
    aliases.verified.by_email(email).exists?
  end

  # for mails about the account: the primary address if it is verified, or the one that was verified first
  def notice_address
    primary = primary_alias&.email
    EmailNormalizer.normalize(primary && verified_address?(primary) ? primary : oldest_verified_alias&.email)
  end

  # The best name of the address that was verified first.
  def oldest_verified_alias(except: nil)
    scope = aliases.verified.where(person_id: person_id)
    scope = scope.where.not(id: Alias.by_email(except)) if except
    first = scope.order(:verified_at, :id).first
    first && scope.by_email(first.email).min_by { |al| [ -al.name_rank, -al.sender_count, al.created_at, al.id ] }
  end

  # Under the lock of the account. Without the login or the address that goes away.
  def sign_in_way_left?(without_identity: nil, without_address: nil)
    return true if identities.where.not(id: without_identity).exists?

    verified = aliases.verified
    verified = verified.where.not(id: aliases.by_email(without_address)) if without_address
    password_digest.present? && verified.exists?
  end

  def can_send_email?
    has_feature?(:email_sending) && identities.send_authorized.exists?
  end

  def has_feature?(name)
    name = name.to_s
    admin? ||
      user_features.exists?(feature: name) ||
      TeamFeature.joins(team: :team_members)
                 .where(feature: name, team_members: { user_id: id })
                 .exists?
  end

  # without the feature the owner can still revoke tokens and disable reviewers
  def agentic_reviewers_access?
    has_feature?(:agentic_reviews) || agentic_reviewers.exists?
  end

  def mentionable_by?(mentioner)
    return false unless mentioner
    return true if anyone?
    shares_team_with?(mentioner)
  end

  def shares_team_with?(other_user)
    return false unless other_user
    team_ids.intersect?(other_user.team_ids)
  end

  # the unique index allows many NULLs but one empty string
  normalizes :username, with: ->(username) { username.presence }
  validates :username, format: { with: /\A[a-zA-Z0-9_\-\.]+\z/, allow_blank: true }
  validates :username, uniqueness: { allow_blank: true, case_sensitive: false }
  validates :username, presence: true, on: :registration
  MIN_PASSWORD_LENGTH = 8
  validates :password, presence: true, confirmation: true, length: { minimum: MIN_PASSWORD_LENGTH },
                       on: [ :registration, :password_change ]
  validates :password_confirmation, presence: true, on: :registration
  validate :username_available_in_reservations
  validate :password_differs_from_mail_password, on: :password_change

  before_save :release_old_username_reservation
  after_save :reserve_username
  after_destroy :release_name_reservation

  def verified?
    verified_at.present?
  end

  def active?
    verified? && deleted_at.nil?
  end

  # Reloads the accounts. By id, see TeamRoster for the whole order.
  def self.lock_accounts(*users)
    users.compact.sort_by(&:id).each { |user| user.lock!(TeamRoster::USER_LOCK) }
    # what was read before the locks can be old
    connection.clear_query_cache
  end

  # Before the locks of the accounts, for everything that can take away an admin.
  def self.lock_admins
    connection.execute("SELECT pg_advisory_xact_lock(hashtextextended('site_admins', 0))")
  end

  def last_admin?
    admin? && User.active.where(admin: true).where.not(id: id).none?
  end

  def self.from_session(session)
    uid = session[:user_id]
    user = uid && active.find_by(id: uid)
    user if user&.session_current?(session)
  end

  def session_current?(session)
    active? && session[:user_id] == id &&
      ActiveSupport::SecurityUtils.secure_compare(session[:auth_fp].to_s, session_fingerprint)
  end

  # Changes with the password and with each end_sessions!, sessions created before are over then.
  def session_fingerprint
    data = "session:#{id}:#{password_digest}"
    data += ":#{session_generation}" if session_generation.positive?
    OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, data)[0, 32]
  end

  # Column with the times => how many in which period. wrong_password_times is only about
  # confirming, a limit for sign ins would let anybody lock out others.
  LIMITS = {
    address_change_times: [ 20, 1.hour ],
    token_change_times: [ 20, 1.hour ],
    wrong_password_times: [ 10, 15.minutes ]
  }.freeze

  # When the next one is allowed, or nil. This and count! are called under the lock of the account.
  def limited_until(column)
    count, period = LIMITS.fetch(column)
    recent = recent_times(column)
    recent[-count] + period if recent.size >= count
  end

  def count!(column)
    update_columns(column => recent_times(column) << Time.current)
  end

  # under the lock of the account
  def end_sessions!
    update_columns(session_generation: session_generation + 1, updated_at: Time.current)
  end

  def self.cleanup_unverified!(older_than: UNVERIFIED_TTL)
    unverified.where(deleted_at: nil).where("created_at < ?", older_than.ago).find_each do |user|
      transaction do
        person = user.person
        UserToken.where(user_id: user.id).delete_all
        user.destroy!
        person.destroy! if person && !person.aliases.exists? && !User.where(person_id: person.id).exists?
      end
    rescue ActiveRecord::InvalidForeignKey => e
      Rails.logger.warn("Unverified user #{user.id} cleanup failed: #{e.message}")
    end
  end

  private

  def recent_times(column)
    since = LIMITS.fetch(column).last.ago
    self[column].select { |time| time > since }
  end

  def username_available_in_reservations
    return if username.blank? || !will_save_change_to_username?

    if NameReservation.reserved?(username) || NameReservation.role_name?(username)
      errors.add(:username, "is reserved")
      return
    end

    normalized = NameReservation.normalize(username)
    existing = NameReservation.find_by(name: normalized)
    return unless existing
    return if existing.owner_type == "User" && existing.owner_id == id
    return if held_by_own_address?(existing)

    errors.add(:username, "is already taken")
  end

  def release_old_username_reservation
    return unless will_save_change_to_username?
    return if username_was.blank?
    old = NameReservation.normalize(username_was)
    address = own_address(old)
    if address && NameReservation.exists?(name: old, owner_type: "User", owner_id: id)
      NameReservation.transfer!(name: old, to: address)
    else
      NameReservation.release_for(self)
    end
  end

  def reserve_username
    return if username.blank? || !saved_change_to_username?
    name = NameReservation.normalize(username)
    existing = NameReservation.find_by(name: name)
    if existing && held_by_own_address?(existing)
      NameReservation.transfer!(name: name, to: self)
    else
      NameReservation.reserve!(name: username, owner: self)
    end
  end

  def own_address(name)
    mailbox&.addresses&.find_by(local_part: name)
  end

  def held_by_own_address?(reservation)
    reservation.owner_type == "MailboxAddress" && own_address(reservation.name)&.id == reservation.owner_id
  end

  def release_name_reservation
    NameReservation.release_for(self)
  end

  def password_differs_from_mail_password
    return if password.blank? || mailbox.nil?
    errors.add(:password, "must differ from your mail password") if MailPasswordHash.matches?(mailbox.password_hash, password)
  end
end
