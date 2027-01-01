class Topic < ApplicationRecord
  CONTRIBUTOR_TYPE_RANK = {
    "core_team" => 1,
    "committer" => 2,
    "major_contributor" => 3,
    "significant_contributor" => 4,
    "past_major_contributor" => 5,
    "past_significant_contributor" => 6
  }.freeze

  belongs_to :creator, class_name: "Alias", inverse_of: :topics
  belongs_to :creator_person, class_name: "Person"
  belongs_to :last_sender_person, class_name: "Person", optional: true
  belongs_to :merged_into_topic, class_name: "Topic", optional: true
  has_many :messages
  has_many :attachments, through: :messages
  has_many :notes, dependent: :destroy
  has_one :feature_group_topic, dependent: :destroy
  has_many :commitfest_patch_topics, dependent: :destroy
  has_many :commitfest_patches, through: :commitfest_patch_topics
  has_many :topic_stars, dependent: :destroy
  has_many :starring_users, through: :topic_stars, source: :user
  has_many :topic_participants, dependent: :delete_all
  has_many :top_topic_participants,
           -> { order(message_count: :desc).limit(5) },
           class_name: "TopicParticipant"
  has_many :contributor_topic_participants,
           -> { where(is_contributor: true).order(message_count: :desc) },
           class_name: "TopicParticipant"
  has_many :topics_merged_into_this, class_name: "Topic", foreign_key: :merged_into_topic_id
  has_one :topic_merge_as_source, class_name: "TopicMerge", foreign_key: :source_topic_id
  has_many :topic_merges_as_target, class_name: "TopicMerge", foreign_key: :target_topic_id
  has_many :topic_mailing_lists, dependent: :destroy
  has_many :mailing_lists, through: :topic_mailing_lists
  has_many :commit_topics, dependent: :destroy
  has_many :commits, through: :commit_topics
  has_many :patchset_runs, dependent: :destroy
  has_one :bug_state, dependent: :destroy
  has_many :wiki_edits, dependent: :destroy

  scope :active, -> { where(merged_into_topic_id: nil) }
  scope :merged, -> { where.not(merged_into_topic_id: nil) }
  scope :hidden_by_default, -> { where(hidden_by_default: true) }
  scope :shown_by_default, -> { where(hidden_by_default: false) }
  # starring wins: an ignored and starred topic stays
  scope :not_ignored_by, ->(user) {
    where("topics.id NOT IN (SELECT topic_id FROM topic_ignores WHERE user_id = :id) " \
          "OR topics.id IN (SELECT topic_id FROM topic_stars WHERE user_id = :id)", id: user.id)
  }

  validates :title, presence: true

  SLUG_FORMAT = /\A[a-z][a-z0-9._-]*\z/
  # t<digits> is the CI image tag namespace
  SLUG_RESERVED = /\A(t\d+|latest)\z/

  # hidden when it has lists and all of them are hidden
  HIDDEN_BY_DEFAULT_SQL = <<~SQL.squish.freeze
    COALESCE((SELECT bool_and(ml.hidden_by_default)
              FROM topic_mailing_lists tml
              JOIN mailing_lists ml ON ml.id = tml.mailing_list_id
              WHERE tml.topic_id = topics.id), false)
  SQL

  # commit_count and last_commit_at are both derived from commit_topics, and
  # every writer funnels through here, so one statement keeps the pair in
  # step. last_commit_at is the thread's landing date, which is what decides
  # whether a later patchset is new work - see PatchCi::CommitCutoff.
  def self.refresh_commit_aggregates!(topic_ids)
    topic_ids = topic_ids.to_a
    return if topic_ids.empty?

    sql = sanitize_sql_array([ <<~SQL, topic_ids ])
      UPDATE topics SET commit_count = sub.n, last_commit_at = sub.last_at
      FROM (
        SELECT t.id,
               (SELECT COUNT(*) FROM commit_topics ct
                 WHERE ct.topic_id = t.id) AS n,
               (SELECT MAX(c.committed_at) FROM commit_topics ct
                  JOIN commits c ON c.id = ct.commit_id
                 WHERE ct.topic_id = t.id) AS last_at
        FROM topics t WHERE t.id IN (?)
      ) sub
      WHERE topics.id = sub.id
    SQL
    connection.execute(sql)
  end

  # waits out a running merge of the thread, then keeps merges off until the
  # transaction ends. Normal row updates still pass
  def self.hold_off_merge!(id)
    lock("FOR KEY SHARE").where(id: id).pick(:id)
  end

  # false if one of them is gone or merged. In id order, like the merge locks them
  def self.hold_off_merges!(ids)
    ids = ids.uniq
    merged = lock("FOR KEY SHARE").where(id: ids).order(:id).pluck(:merged_into_topic_id)
    merged.size == ids.size && merged.none?
  end

  def self.refresh_hidden_by_default!(topic_ids)
    where(id: topic_ids)
      .where("topics.hidden_by_default <> #{HIDDEN_BY_DEFAULT_SQL}")
      .update_all("hidden_by_default = #{HIDDEN_BY_DEFAULT_SQL}")
  end

  before_validation :normalize_slug

  with_options if: :will_save_change_to_slug?, allow_nil: true do
    validates :slug, length: { in: 2..64 },
                     format: { with: SLUG_FORMAT,
                               message: "must start with a letter and use only letters, digits, '.', '_' or '-'" },
                     uniqueness: true
  end
  validate :slug_not_reserved, if: :will_save_change_to_slug?

  def creator_display_alias
    creator_person&.avatar_alias || creator
  end

  def creator_display_name
    creator_person&.safe_public_name || creator&.name || "Unknown"
  end

  # id tiebreak: same-second messages must keep a stable order, branch names
  # derived from this index depend on it
  def chronological_message_ids
    messages.order(:created_at, :id).pluck(:id)
  end

  def chronological_index_of(message)
    chronological_message_ids.index(message.id).to_i + 1
  end

  def participant_aliases(limit: 10)
    # Get all unique senders from messages, with their message counts
    sender_counts = messages.group(:sender_id)
                            .select("sender_id, COUNT(*) as message_count")
                            .order("message_count DESC")
                            .limit(50)
                            .index_by(&:sender_id)

    sender_ids = sender_counts.keys
    senders_by_id = Alias.includes(person: :contributor_memberships).where(id: sender_ids).index_by(&:id)

    first_sender = messages.order(:created_at).first.sender
    last_sender = messages.order(:created_at).last.sender

    participants = []

    participants << first_sender if first_sender

    first_and_last = [ first_sender&.id, last_sender&.id ].compact.uniq
    other_senders = sender_ids - first_and_last
    other_participants = other_senders
      .map { |id| senders_by_id[id] }
      .compact
      .sort_by { |s| -sender_counts[s.id].message_count }
      .take(limit - first_and_last.length)

    participants.concat(other_participants)

    if last_sender && last_sender.id != first_sender&.id
      participants << last_sender
    end

    participants
  end

  def participant_alias_stats(limit: 10)
    stats = messages.group(:sender_id)
                    .select("sender_id, COUNT(*) as message_count, MAX(messages.created_at) AS last_at")
                    .order("message_count DESC")
                    .limit(50)
                    .index_by(&:sender_id)

    first_sender = messages.order(:created_at).first&.sender
    last_sender = messages.order(:created_at).last&.sender

    missing_ids = [ first_sender&.id, last_sender&.id ].compact.uniq - stats.keys
    if missing_ids.any?
      extra_stats = messages.where(sender_id: missing_ids)
                            .group(:sender_id)
                            .select("sender_id, COUNT(*) as message_count, MAX(messages.created_at) AS last_at")
                            .index_by(&:sender_id)
      stats.merge!(extra_stats)
    end

    sender_ids = stats.keys
    senders_by_id = Alias.includes(person: :contributor_memberships).where(id: sender_ids).index_by(&:id)

    entry_for = lambda do |alias_record|
      return nil unless alias_record

      stat = stats[alias_record.id]
      {
        alias: alias_record,
        person: alias_record.person,
        message_count: stat&.read_attribute(:message_count)&.to_i,
        last_at: stat&.read_attribute(:last_at)
      }
    end

    participants = []

    participants << entry_for.call(first_sender) if first_sender

    first_and_last = [ first_sender&.id, last_sender&.id ].compact.uniq
    other_senders = sender_ids - first_and_last
    remaining = [ limit - first_and_last.length, 0 ].max
    other_participants = other_senders
      .map { |id| senders_by_id[id] }
      .compact
      .sort_by { |s| -stats[s.id].read_attribute(:message_count).to_i }
      .take(remaining)

    participants.concat(other_participants.map { |alias_record| entry_for.call(alias_record) }.compact)

    if last_sender && last_sender.id != first_sender&.id
      participants << entry_for.call(last_sender)
    end

    participants.compact
  end

  def has_contributor_activity?
    @has_contributor_activity ||= begin
      contributor_people = ContributorMembership.select(:person_id).distinct
      messages.joins(sender: :person).where(people: { id: contributor_people }).exists?
    end
  end

  def has_core_team_activity?
    @has_core_team_activity ||= begin
      core_people = ContributorMembership.core_team.select(:person_id)
      messages.joins(sender: :person).where(people: { id: core_people }).exists?
    end
  end

  def has_committer_activity?
    @has_committer_activity ||= begin
      committer_people = ContributorMembership.committer.select(:person_id)
      messages.joins(sender: :person).where(people: { id: committer_people }).exists?
    end
  end

  def contributor_participants
    @contributor_participants ||= begin
      contributor_ids = ContributorMembership.select(:person_id).distinct
      return [] unless contributor_ids.exists?

      stats = messages.joins(sender: :person)
                      .where(people: { id: contributor_ids })
                      .group("people.id")
                      .select("people.id AS person_id, COUNT(*) AS message_count, MAX(messages.created_at) AS last_at")

      people = Person.includes(:default_alias, :contributor_memberships).where(id: stats.map(&:person_id)).index_by(&:id)
      Person.preload_public_visibility(people.values)

      stats.map do |row|
        person = people[row.person_id]
        alias_record = person&.avatar_alias
        next unless alias_record

        {
          alias: alias_record,
          person: person,
          message_count: row.read_attribute(:message_count).to_i,
          last_at: row.read_attribute(:last_at)
        }
      end.compact.sort_by { |p| [ -p[:message_count], p[:person].display_name ] }
    end
  end

  def highest_contributor_activity
    return "core_team" if has_core_team_activity?
    return "committer" if has_committer_activity?
    return "contributor" if has_contributor_activity?
    nil
  end

  # Rebuild topic_participants from messages and update denormalized counts
  def recalculate_participants!
    contributor_person_ids = ContributorMembership.distinct.pluck(:person_id).to_set

    # Aggregate message stats per person
    stats = messages.group(:sender_person_id)
                    .select(
                      "sender_person_id",
                      "COUNT(*) AS msg_count",
                      "MIN(messages.created_at) AS first_at",
                      "MAX(messages.created_at) AS last_at"
                    )

    # Clear existing participants and rebuild
    topic_participants.delete_all

    stats.each do |row|
      person_id = row.sender_person_id
      TopicParticipant.create!(
        topic_id: id,
        person_id: person_id,
        message_count: row.msg_count,
        first_message_at: row.first_at,
        last_message_at: row.last_at,
        is_contributor: contributor_person_ids.include?(person_id)
      )
    end

    update_denormalized_counts!
  end

  def self.refresh_participant_counts!(topic_ids)
    ids = Array(topic_ids).map(&:to_i).uniq
    return if ids.empty?

    ids.each_slice(1000) do |batch|
      sql = sanitize_sql_array([ <<~SQL, { ids: batch } ])
        UPDATE topics
        SET participant_count = sub.p_count,
            contributor_participant_count = sub.c_count,
            highest_contributor_type = sub.highest_type
        FROM (
          SELECT t.id,
                 COALESCE(tp_stats.p_count, 0) AS p_count,
                 COALESCE(tp_stats.c_count, 0) AS c_count,
                 highest.contributor_type AS highest_type
          FROM topics t
          LEFT JOIN (
            SELECT topic_id,
                   COUNT(*) AS p_count,
                   COUNT(*) FILTER (WHERE is_contributor) AS c_count
            FROM topic_participants
            WHERE topic_id IN (:ids)
            GROUP BY topic_id
          ) tp_stats ON tp_stats.topic_id = t.id
          LEFT JOIN (
            SELECT DISTINCT ON (tp.topic_id)
                   tp.topic_id,
                   cm.contributor_type
            FROM topic_participants tp
            JOIN contributor_memberships cm ON cm.person_id = tp.person_id
            WHERE tp.topic_id IN (:ids)
              AND tp.is_contributor = true
            ORDER BY tp.topic_id,
              CASE cm.contributor_type
                WHEN 'core_team' THEN 1
                WHEN 'committer' THEN 2
                WHEN 'major_contributor' THEN 3
                WHEN 'significant_contributor' THEN 4
                WHEN 'past_major_contributor' THEN 5
                WHEN 'past_significant_contributor' THEN 6
                ELSE 99
              END ASC
          ) highest ON highest.topic_id = t.id
          WHERE t.id IN (:ids)
        ) sub
        WHERE topics.id = sub.id
      SQL
      connection.execute(sql)
    end
  end

  # Update denormalized counts on the topic from topic_participants
  def update_denormalized_counts!
    last_msg = messages.order(created_at: :desc, id: :desc).first

    participants = topic_participants.reload
    contributor_participants_rel = participants.where(is_contributor: true)

    # Calculate highest contributor type from actual contributor memberships
    highest_type = nil
    if contributor_participants_rel.exists?
      contributor_person_ids = contributor_participants_rel.pluck(:person_id)
      types = ContributorMembership.where(person_id: contributor_person_ids).pluck(:contributor_type)
      highest_type = types.min_by { |t| CONTRIBUTOR_TYPE_RANK[t] || 99 }
    end

    update_columns(
      participant_count: participants.count,
      contributor_participant_count: contributor_participants_rel.count,
      highest_contributor_type: highest_type,
      message_count: messages.count,
      last_message_at: last_msg&.created_at,
      last_message_id: last_msg&.id,
      last_sender_person_id: last_msg&.sender_person_id
    )
  end

  # Resync only the denormalized last-message columns. Message create/destroy
  # keep these current, but a message whose created_at changes afterwards leaves
  # them pointing at the wrong timestamp.
  def resync_last_message!
    last_msg = messages.order(created_at: :desc, id: :desc).first

    update_columns(
      last_message_at: last_msg&.created_at,
      last_message_id: last_msg&.id,
      last_sender_person_id: last_msg&.sender_person_id
    )
  end

  def self.commitfest_summaries(topic_ids)
    ids = Array(topic_ids).map(&:to_i).uniq
    return {} if ids.empty?

    sql = ApplicationRecord.sanitize_sql_array([ <<~SQL, ids ])
      SELECT DISTINCT ON (cptop.topic_id)
        cptop.topic_id,
        cf.external_id AS commitfest_external_id,
        cf.name AS commitfest_name,
        cf.end_date AS commitfest_end_date,
        pcc.status AS status,
        pcc.ci_status AS ci_status,
        pcc.ci_score AS ci_score,
        cp.reviewers AS reviewers,
        cp.committer AS committer,
        cp.external_id AS patch_external_id,
        (
          SELECT array_agg(DISTINCT ct.name)
          FROM commitfest_patch_tags cpt
          JOIN commitfest_tags ct ON ct.id = cpt.commitfest_tag_id
          WHERE cpt.commitfest_patch_id = cp.id
        ) AS tag_names
      FROM commitfest_patch_topics cptop
      JOIN commitfest_patches cp ON cp.id = cptop.commitfest_patch_id
      JOIN commitfest_patch_commitfests pcc ON pcc.commitfest_patch_id = cp.id
      JOIN commitfests cf ON cf.id = pcc.commitfest_id
      WHERE cptop.topic_id IN (?)
      ORDER BY cptop.topic_id, cf.end_date DESC, cf.start_date DESC
    SQL

    rows = connection.select_all(sql)
    rows.each_with_object({}) do |row, acc|
      tags = parse_pg_array(row["tag_names"])
      reviewers = parse_csv_list(row["reviewers"])
      acc[row["topic_id"].to_i] = {
        commitfest_external_id: row["commitfest_external_id"].to_i,
        commitfest_name: row["commitfest_name"].to_s,
        status: row["status"].to_s,
        ci_status: row["ci_status"].to_s.presence,
        ci_score: row["ci_score"],
        reviewers: reviewers,
        committer: row["committer"].to_s.strip.presence,
        patch_external_id: row["patch_external_id"].to_i,
        tags: tags,
        committed: row["status"].to_s == "Committed"
      }
    end
  end

  # topic_id => { groups: [Commit.group_backports entries] }
  # body left out of the select on purpose, these rows are index-row display
  # data, not full commit records. No count key here on purpose: groups is
  # already the post-collapse list, callers count from that.
  def self.commit_summaries(topic_ids)
    ids = Array(topic_ids).map(&:to_i).uniq
    return {} if ids.empty?

    rows = Commit
      .joins(:commit_topics)
      .where(commit_topics: { topic_id: ids })
      .select(<<~COLUMNS.squish)
        commits.id, commits.sha, commits.subject, commits.branches,
        commits.released_in, commits.released_at, commits.committed_at,
        commits.committer_name, commits.cherry_picked_from_sha,
        commits.authored_at, commit_topics.topic_id AS ct_topic_id
      COLUMNS
      .order(committed_at: :desc)

    rows.group_by { |row| row.ct_topic_id.to_i }.transform_values do |commits|
      { groups: Commit.group_backports(commits) }
    end
  end

  def self.parse_pg_array(value)
    return [] if value.blank?
    text = value.to_s
    return [] if text == "{}"
    text = text[1..-2] if text.start_with?("{") && text.end_with?("}")
    text.split(",").map { |item| item.delete_prefix('"').delete_suffix('"') }.map(&:strip).reject(&:blank?)
  end

  def self.parse_csv_list(value)
    return [] if value.blank?
    value.to_s.split(",").map(&:strip).reject(&:blank?).uniq
  end

  def merged?
    merged_into_topic_id.present?
  end

  def final_topic
    return self unless merged?

    visited = Set.new([ id ])
    current = merged_into_topic

    while current&.merged?
      break if visited.include?(current.id) # Prevent infinite loops

      visited << current.id
      current = current.merged_into_topic
    end

    current || self
  end

  def self.normalize_title(title)
    title.to_s
         .gsub(/\A\s*(Re|Fwd|Fw):\s*/i, "")
         .gsub(/\s+/, " ")
         .strip
  end

  def self.suggest_merge_targets(source_topic, limit: 10)
    normalized = normalize_title(source_topic.title)
    return none if normalized.blank?

    active
      .where.not(id: source_topic.id)
      .where("similarity(title, ?) > 0.3", normalized)
      .order(Arel.sql(sanitize_sql_array([ "similarity(title, ?) DESC", normalized ])))
      .limit(limit)
  end

  def slug_editable_by?(user)
    return false unless user
    user.admin? || (user.person_id.present? && user.person_id == creator_person_id)
  end

  private

  def normalize_slug
    self.slug = slug.to_s.strip.downcase.presence
  end

  def slug_not_reserved
    return if slug.nil?
    errors.add(:slug, "is reserved") if slug.match?(SLUG_RESERVED)
    errors.add(:slug, "can't contain '..'") if slug.include?("..")
  end
end
