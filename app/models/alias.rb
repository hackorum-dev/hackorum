class Alias < ApplicationRecord
  belongs_to :person
  belongs_to :user, optional: true
  has_many :topics, class_name: "Topic", foreign_key: "creator_id", inverse_of: :creator
  has_many :messages, class_name: "Message", foreign_key: "sender_id", inverse_of: :sender
  has_many :attachments, through: :messages

  validates :name, presence: true
  validates :email, presence: true
  validates :name, uniqueness: { scope: :email }

  after_commit :auto_star_recent_topics, if: :saved_change_to_user_id?
  after_commit :queue_person_id_propagation, if: :saved_change_to_person_id?


  scope :by_email, ->(email) {
    where("lower(trim(email)) = lower(trim(?))", email)
  }

  # person merges move aliases without setting user_id, so the person's
  # owner counts too, not just alias.user_id
  def self.claimed_by_other?(email, user)
    scope = by_email(email)
    scope.where.not(user_id: [ nil, user&.id ]).exists? ||
      scope.where(person_id: User.active.where.not(id: user&.id).select(:person_id)).exists?
  end

  scope :verified, -> { where.not(verified_at: nil) }

  PUBLICLY_USED_SQL = <<~SQL.squish.freeze
    aliases.sender_count > 0
    OR EXISTS (SELECT 1 FROM mentions WHERE mentions.alias_id = aliases.id)
    OR EXISTS (SELECT 1 FROM topics WHERE topics.creator_id = aliases.id)
    OR EXISTS (
      SELECT 1 FROM commit_people
      WHERE commit_people.person_id = aliases.person_id
        AND commit_people.source = 'parsed'
        AND commit_people.raw_email IS NOT NULL
        AND lower(trim(commit_people.raw_email)) = lower(trim(aliases.email))
    )
    OR EXISTS (
      SELECT 1 FROM contributor_memberships
      WHERE contributor_memberships.person_id = aliases.person_id
        AND contributor_memberships.email IS NOT NULL
        AND lower(trim(contributor_memberships.email)) = lower(trim(aliases.email))
    )
  SQL

  TRUSTED_PUBLIC_SQL = <<~SQL.squish.freeze
    EXISTS (
      SELECT 1 FROM messages
      WHERE messages.sender_id = aliases.id
        AND messages.trusted_author = true
    )
    OR EXISTS (
      SELECT 1 FROM mentions
      INNER JOIN messages ON messages.id = mentions.message_id
      WHERE mentions.alias_id = aliases.id
        AND messages.trusted_author = true
    )
    OR EXISTS (
      SELECT 1 FROM commit_people
      WHERE commit_people.person_id = aliases.person_id
        AND commit_people.source = 'parsed'
        AND commit_people.raw_email IS NOT NULL
        AND lower(trim(commit_people.raw_email)) = lower(trim(aliases.email))
    )
    OR EXISTS (
      SELECT 1 FROM contributor_memberships
      WHERE contributor_memberships.person_id = aliases.person_id
        AND contributor_memberships.email IS NOT NULL
        AND lower(trim(contributor_memberships.email)) = lower(trim(aliases.email))
    )
  SQL
  scope :with_sent_messages, -> { where("sender_count > 0") }
  scope :mention_only, -> { where(sender_count: 0) }
  scope :publicly_used, -> { where(PUBLICLY_USED_SQL) }
  scope :trusted_public, -> { where(TRUSTED_PUBLIC_SQL) }

  def publicly_used?
    return true if sender_count.to_i > 0
    return @preloaded_publicly_used if defined?(@preloaded_publicly_used)

    self.class.where(id: id).publicly_used.exists?
  end

  def trusted_public?
    return @preloaded_trusted_public if defined?(@preloaded_trusted_public)

    self.class.where(id: id).trusted_public.exists?
  end

  def set_preloaded_publicly_used(value)
    @preloaded_publicly_used = value
  end

  def set_preloaded_trusted_public(value)
    @preloaded_trusted_public = value
  end

  def reload(*)
    remove_instance_variable(:@preloaded_publicly_used) if defined?(@preloaded_publicly_used)
    remove_instance_variable(:@preloaded_trusted_public) if defined?(@preloaded_trusted_public)
    @contributor_membership_types = nil
    super
  end

  def same_address?(other)
    email.to_s.strip.casecmp?(other&.email.to_s.strip)
  end

  def in_use?
    sender_count.positive? || Message.exists?(sender_id: id) || Mention.exists?(alias_id: id) ||
      OutgoingDraft.exists?(sender_alias_id: id)
  end

  # Takes it away from its account. What is still used stays on the person.
  def release!
    return detach! if in_use?

    begin
      self.class.transaction(requires_new: true) { delete }
    rescue ActiveRecord::InvalidForeignKey
      detach!
    end
  end

  def mention_only?
    sender_count == 0
  end

  def noname?
    name == "Noname"
  end

  # 2 a real name, 1 a bare address, 0 Noname
  def name_rank
    return 0 if noname?

    name.to_s.include?("@") ? 1 : 2
  end

  def gravatar_url(size: 80)
    require "digest/md5"
    hash = Digest::MD5.hexdigest(email.downcase.strip)
    "https://www.gravatar.com/avatar/#{hash}?s=#{size}&d=identicon"
  end

  def display_gravatar_url(size: 80)
    (person&.avatar_alias || self).gravatar_url(size: size)
  end

  def contributor
    person
  end

  CONTRIBUTOR_RANK = {
    "core_team" => 1,
    "committer" => 2,
    "major_contributor" => 3,
    "significant_contributor" => 4,
    "past_major_contributor" => 5,
    "past_significant_contributor" => 6
  }.freeze

  def contributor?
    contributor_membership_types.any?
  end

  def contributor_type
    types = contributor_membership_types
    return nil if types.empty?

    types.min_by { |t| CONTRIBUTOR_RANK[t] || 99 }
  end

  def core_team?
    contributor_membership_types.include?("core_team")
  end

  def committer?
    contributor_membership_types.include?("committer")
  end

  def past_contributor?
    types = contributor_membership_types
    types.include?("past_major_contributor") || types.include?("past_significant_contributor")
  end

  def current_contributor?
    contributor? && !past_contributor?
  end

  def major_contributor?
    contributor_membership_types.include?("major_contributor")
  end

  def significant_contributor?
    contributor_membership_types.include?("significant_contributor")
  end

  def contributor_membership_types
    return [] unless person

    @contributor_membership_types ||= person.contributor_memberships.load.map(&:contributor_type)
  end

  def contributor_badge
    return nil unless contributor?

    case contributor_type
    when "core_team" then "Core Team"
    when "committer" then "Committer"
    when "major_contributor" then "Major Contributor"
    when "significant_contributor" then "Contributor"
    when "past_major_contributor" then "Past Contributor"
    when "past_significant_contributor" then "Past Contributor"
    end
  end

  private

  def detach!
    update_columns(user_id: nil, verified_at: nil)
  end

  def queue_person_id_propagation
    return unless person_id.present?

    old_person_id = person_id_before_last_save
    PersonIdPropagationJob.perform_later(id, person_id, old_person_id)
  end

  def auto_star_recent_topics
    return unless user_id.present?

    one_year_ago = 1.year.ago

    topic_ids = Message.joins("INNER JOIN topics ON topics.id = messages.topic_id")
                       .where(messages: { sender_id: id, trusted_author: true })
                       .where("topics.updated_at >= ?", one_year_ago)
                       .distinct
                       .pluck(:topic_id)

    topic_ids.each do |topic_id|
      TopicStar.find_or_create_by(user_id: user_id, topic_id: topic_id)
    rescue ActiveRecord::RecordNotUnique
    end
  end
end
