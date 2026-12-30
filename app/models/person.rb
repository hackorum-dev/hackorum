class Person < ApplicationRecord
  class AttachAliasError < StandardError; end
  class AbsorbError < StandardError; end

  has_one :user
  has_many :aliases
  has_many :contributor_memberships, dependent: :destroy
  has_many :created_topics, class_name: "Topic", foreign_key: "creator_person_id"
  has_many :sent_messages, class_name: "Message", foreign_key: "sender_person_id"
  has_many :mentions
  has_many :topic_participants
  has_many :affiliations, class_name: "PersonAffiliation", dependent: :destroy

  belongs_to :default_alias, class_name: "Alias", optional: true

  scope :matching, ->(query) {
    like = "%#{ActiveRecord::Base.sanitize_sql_like(query.to_s.strip)}%"
    where(
      "EXISTS (SELECT 1 FROM aliases WHERE aliases.person_id = people.id " \
      "AND (aliases.email ILIKE :q OR aliases.name ILIKE :q))",
      q: like
    )
  }

  scope :registered, -> {
    where("EXISTS (SELECT 1 FROM users WHERE users.person_id = people.id AND users.deleted_at IS NULL AND users.verified_at IS NOT NULL)")
  }

  scope :unregistered, -> {
    where("NOT EXISTS (SELECT 1 FROM users WHERE users.person_id = people.id AND users.deleted_at IS NULL AND users.verified_at IS NOT NULL)")
  }

  scope :with_senders, -> {
    where("EXISTS (SELECT 1 FROM aliases WHERE aliases.person_id = people.id AND aliases.sender_count > 0)")
  }

  def display_alias
    default_alias || aliases.min_by { |a| [ a.created_at, a.id ] }
  end

  def display_name
    display_alias&.name || "Unknown"
  end

  CONTRIBUTOR_RANK = {
    "core_team" => 1,
    "committer" => 2,
    "major_contributor" => 3,
    "significant_contributor" => 4,
    "past_major_contributor" => 5,
    "past_significant_contributor" => 6
  }.freeze

  def contributor_membership_types
    @contributor_membership_types ||= contributor_memberships.load.map(&:contributor_type)
  end

  def contributor?
    contributor_membership_types.any?
  end

  def contributor_type
    types = contributor_membership_types
    return nil if types.empty?
    types.min_by { |t| CONTRIBUTOR_RANK[t] || 99 }
  end

  def contributor_badge
    case contributor_type
    when "core_team" then "Core Team"
    when "committer" then "Committer"
    when "major_contributor" then "Major Contributor"
    when "significant_contributor" then "Contributor"
    when "past_major_contributor" then "Past Contributor"
    when "past_significant_contributor" then "Past Contributor"
    end
  end

  def core_team?
    contributor_membership_types.include?("core_team")
  end

  def committer?
    contributor_membership_types.include?("committer")
  end

  def major_contributor?
    contributor_membership_types.include?("major_contributor")
  end

  def significant_contributor?
    contributor_membership_types.include?("significant_contributor")
  end

  def past_contributor?
    types = contributor_membership_types
    types.include?("past_major_contributor") || types.include?("past_significant_contributor")
  end

  def self.find_by_email(email)
    Alias.by_email(email).where.not(person_id: nil).includes(:person).first&.person
  end

  def self.find_or_create_by_email(email)
    find_by_email(email) || create!
  end

  def self.attach_alias_group!(email, person:, user: nil)
    scope = Alias.by_email(email)
    scope = scope.where(user_id: [ nil, user.id ]) if user
    scope.update_all(person_id: person.id)
  end

  def guarded?
    ContributorMembership.where(person_id: id).exists? ||
      Alias.where(person_id: id).pick(Arel.sql("COUNT(DISTINCT lower(trim(email)))")).to_i > 1
  end

  def attach_alias!(alias_record, user: nil)
    transaction do
      old_person = alias_record.person
      if old_person && old_person.id != id
        if old_person.guarded?
          raise AttachAliasError, "Cannot move alias out of guarded person ##{old_person.id}"
        end
        if User.where(person_id: old_person.id).exists?
          raise AttachAliasError, "Cannot move alias out of person ##{old_person.id} referenced by a user"
        end
      end

      alias_record.update!(person_id: id, user_id: user&.id || alias_record.user_id)
      cleanup_orphaned_person(old_person) if old_person && old_person.id != id
    end
  end

  def absorb!(source_person)
    raise AbsorbError, "Source person is required" if source_person.nil?
    raise AbsorbError, "Cannot absorb a person into itself" if source_person.id == id
    raise AbsorbError, "Source person has a user account" if User.where(person_id: source_person.id).exists?

    transaction do
      conn = self.class.connection
      now = Time.current

      old_target_types = ContributorMembership.where(person_id: id).pluck(:contributor_type).sort.uniq
      old_source_types = ContributorMembership.where(person_id: source_person.id).pluck(:contributor_type).sort.uniq

      Alias.where(person_id: source_person.id).update_all(person_id: id)

      if old_source_types.any?
        ContributorMembership.where(person_id: source_person.id)
                             .where.not(contributor_type: old_target_types)
                             .update_all(person_id: id)
        ContributorMembership.where(person_id: source_person.id).delete_all
      end
      @contributor_membership_types = nil
      contributor_memberships.reset

      new_types = (old_target_types | old_source_types).sort
      target_is_contributor = new_types.any?
      target_types_changed = new_types != old_target_types
      source_types_changed = new_types != old_source_types

      target_pre_existing_topic_ids = if target_types_changed
        TopicParticipant.where(person_id: id).pluck(:topic_id)
      else
        []
      end

      overlap_topic_ids = conn.select_values(
        ActiveRecord::Base.sanitize_sql_array([ <<~SQL, target_is_contributor, now, id, source_person.id ])
          UPDATE topic_participants AS target_tp
          SET message_count = target_tp.message_count + source_tp.message_count,
              first_message_at = LEAST(target_tp.first_message_at, source_tp.first_message_at),
              last_message_at = GREATEST(target_tp.last_message_at, source_tp.last_message_at),
              is_contributor = ?,
              updated_at = ?
          FROM topic_participants AS source_tp
          WHERE target_tp.person_id = ?
            AND source_tp.person_id = ?
            AND target_tp.topic_id = source_tp.topic_id
          RETURNING target_tp.topic_id
        SQL
      ).map(&:to_i)

      if overlap_topic_ids.any?
        conn.execute(
          ActiveRecord::Base.sanitize_sql_array([ <<~SQL, source_person.id, id ])
            DELETE FROM topic_participants AS source_tp
            USING topic_participants AS target_tp
            WHERE source_tp.person_id = ?
              AND target_tp.person_id = ?
              AND source_tp.topic_id = target_tp.topic_id
          SQL
        )
      end

      source_only_topic_ids = if source_types_changed
        conn.select_values(
          ActiveRecord::Base.sanitize_sql_array([ <<~SQL, id, target_is_contributor, now, source_person.id ])
            UPDATE topic_participants
            SET person_id = ?, is_contributor = ?, updated_at = ?
            WHERE person_id = ?
            RETURNING topic_id
          SQL
        ).map(&:to_i)
      else
        TopicParticipant.where(person_id: source_person.id)
                        .update_all(person_id: id, is_contributor: target_is_contributor, updated_at: now)
        []
      end

      if target_is_contributor && target_types_changed
        TopicParticipant.where(person_id: id, is_contributor: false)
                        .update_all(is_contributor: true, updated_at: now)
      end

      Topic.where(creator_person_id: source_person.id).update_all(creator_person_id: id)
      Topic.where(last_sender_person_id: source_person.id).update_all(last_sender_person_id: id)
      Message.where(sender_person_id: source_person.id).update_all(sender_person_id: id)
      FeedEvent.where(author_person_id: source_person.id).update_all(author_person_id: id)
      Mention.where(person_id: source_person.id).update_all(person_id: id)

      moved_commit_ids = CommitPerson.where(person_id: source_person.id).distinct.pluck(:commit_id)
      if moved_commit_ids.any?
        CommitPerson.where(person_id: source_person.id).update_all(person_id: id)
        moved_commit_ids.each_slice(1000) { |ids| CommitterReviewer.sync!(ids) }
      end

      PersonAffiliation.where(person_id: source_person.id)
                       .where(
                         "NOT EXISTS (SELECT 1 FROM person_affiliations t WHERE t.person_id = ? " \
                         "AND t.company = person_affiliations.company AND t.since IS NOT DISTINCT FROM person_affiliations.since)",
                         id
                       )
                       .update_all(person_id: id)
      PersonAffiliation.where(person_id: source_person.id).delete_all
      affiliations.reset

      source_person.contributor_memberships.reset
      source_person.affiliations.reset
      source_person.update_columns(default_alias_id: nil)
      source_person.destroy!

      recount_topic_ids = (overlap_topic_ids + target_pre_existing_topic_ids + source_only_topic_ids).uniq
      Topic.refresh_participant_counts!(recount_topic_ids) if recount_topic_ids.any?
    end
  end

  def cleanup_orphaned_person(person)
    return if User.where(person_id: person.id).exists?
    return if Alias.where(person_id: person.id).exists?
    reassign_authored_records(person)
    affiliations.reset
    person.contributor_memberships.reset
    person.affiliations.reset
    person.update_columns(default_alias_id: nil)
    person.destroy!
  end

  def reassign_authored_records(old_person)
    Topic.where(creator_person_id: old_person.id).update_all(creator_person_id: id)
    Topic.where(last_sender_person_id: old_person.id).update_all(last_sender_person_id: id)
    Message.where(sender_person_id: old_person.id).update_all(sender_person_id: id)
    FeedEvent.where(author_person_id: old_person.id).update_all(author_person_id: id)
    Mention.where(person_id: old_person.id).update_all(person_id: id)
    moved = CommitPerson.where(person_id: old_person.id).distinct.pluck(:commit_id)
    CommitPerson.where(person_id: old_person.id).update_all(person_id: id)
    moved.each_slice(1000) { |ids| CommitterReviewer.sync!(ids) }
    TopicParticipant.where(person_id: old_person.id).where.not(topic_id: TopicParticipant.where(person_id: id).select(:topic_id)).update_all(person_id: id)
    TopicParticipant.where(person_id: old_person.id).delete_all
    PersonAffiliation.where(person_id: old_person.id).where("NOT EXISTS (SELECT 1 FROM person_affiliations t WHERE t.person_id = ? AND t.company = person_affiliations.company AND t.since IS NOT DISTINCT FROM person_affiliations.since)", id).update_all(person_id: id)
  end

  def recalculate_default_alias!
    best = find_best_default_alias
    update!(default_alias: best) if best && best.id != default_alias_id
  end

  # A real name beats a bare address beats Noname; then senders, by count.
  # Only mention-only Noname aliases left: keep the current one.
  def find_best_default_alias
    best = aliases.reload.min_by { |a| [ -a.name_rank, a.sender_count.positive? ? 0 : 1, -a.sender_count, a.created_at ] }
    return default_alias || best if best && best.name_rank.zero? && best.sender_count.zero?

    best
  end
end
