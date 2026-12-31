class Person < ApplicationRecord
  class AttachAliasError < StandardError; end
  class AbsorbError < StandardError; end

  has_one :user, inverse_of: :person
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

  PUBLICLY_VISIBLE_SQL = <<~SQL.squish.freeze
    EXISTS (SELECT 1 FROM aliases WHERE aliases.person_id = people.id AND aliases.sender_count > 0)
    OR EXISTS (SELECT 1 FROM mentions WHERE mentions.person_id = people.id)
    OR EXISTS (SELECT 1 FROM topics WHERE topics.creator_person_id = people.id)
    OR EXISTS (
      SELECT 1 FROM topics
      INNER JOIN aliases ON aliases.id = topics.creator_id
      WHERE aliases.person_id = people.id
    )
    OR EXISTS (SELECT 1 FROM commit_people WHERE commit_people.person_id = people.id)
    OR EXISTS (SELECT 1 FROM contributor_memberships WHERE contributor_memberships.person_id = people.id)
  SQL

  scope :with_senders, -> {
    where("EXISTS (SELECT 1 FROM aliases WHERE aliases.person_id = people.id AND aliases.sender_count > 0)")
  }

  scope :publicly_visible, -> { where(PUBLICLY_VISIBLE_SQL) }

  def self.preload_public_visibility(people)
    records = Array(people).compact.uniq(&:__id__)
    return if records.empty?

    missing_default = records.reject { |p| p.association(:default_alias).loaded? }
    ActiveRecord::Associations::Preloader.new(records: missing_default, associations: :default_alias).call if missing_default.any?

    need_user = records.select { |p| (p.default_alias.nil? || p.default_alias.name.include?("@")) && !p.association(:user).loaded? }
    ActiveRecord::Associations::Preloader.new(records: need_user, associations: :user).call if need_user.any?

    zero_sender_defaults = records.filter_map(&:default_alias).select { |a| a.sender_count.to_i == 0 }.uniq(&:__id__)
    if zero_sender_defaults.any?
      public_alias_ids = Alias.where(id: zero_sender_defaults.map(&:id).uniq).publicly_used.pluck(:id).to_set
      zero_sender_defaults.each { |a| a.set_preloaded_publicly_used(public_alias_ids.include?(a.id)) }
    end

    bare_email_defaults = records.filter_map(&:default_alias).select { |a| a.name.include?("@") }.uniq(&:__id__)
    if bare_email_defaults.any?
      trusted_alias_ids = Alias.where(id: bare_email_defaults.map(&:id).uniq).trusted_public.pluck(:id).to_set
      bare_email_defaults.each { |a| a.set_preloaded_trusted_public(trusted_alias_ids.include?(a.id)) }
    end

    public_by_default, remaining = records.partition { |p| p.default_alias&.publicly_used? }
    public_by_default.each { |p| p.set_preloaded_public_profile(true) }

    if remaining.any?
      visible_ids = where(id: remaining.map(&:id).uniq).publicly_visible.pluck(:id).to_set
      remaining.each { |p| p.set_preloaded_public_profile(visible_ids.include?(p.id)) }

      visible_remaining = remaining.select { |p| visible_ids.include?(p.id) }
      best_by_person = if visible_remaining.any?
        Alias.where(person_id: visible_remaining.map(&:id).uniq).publicly_used
             .select("DISTINCT ON (aliases.person_id) aliases.*")
             .order("aliases.person_id, aliases.created_at ASC, aliases.id ASC")
             .index_by(&:person_id)
      else
        {}
      end
      remaining.each { |p| p.set_preloaded_best_public_alias(best_by_person[p.id]) }
    end

    need_trusted = records.select do |p|
      da = p.default_alias
      da.nil? || (da.name.include?("@") && !da.trusted_public? && !(p.user.nil? && da.publicly_used?))
    end
    if need_trusted.any?
      trusted_by_person = Alias.where(person_id: need_trusted.map(&:id).uniq).trusted_public
                               .select("DISTINCT ON (aliases.person_id) aliases.*")
                               .order("aliases.person_id, aliases.created_at ASC, aliases.id ASC")
                               .index_by(&:person_id)
      need_trusted.each { |p| p.set_preloaded_earliest_trusted_public_alias(trusted_by_person[p.id]) }
    end
  end

  def self.preload_safe_public_names(people)
    records = Array(people).compact.uniq(&:__id__)
    return if records.empty?

    missing_default = records.reject { |p| p.association(:default_alias).loaded? }
    ActiveRecord::Associations::Preloader.new(records: missing_default, associations: :default_alias).call if missing_default.any?

    need_check = records.select { |p| p.default_alias.nil? || p.default_alias.name.include?("@") }
    return if need_check.empty?

    need_user = need_check.reject { |p| p.association(:user).loaded? }
    ActiveRecord::Associations::Preloader.new(records: need_user, associations: :user).call if need_user.any?

    userless_bare_defaults = need_check
      .select { |p| p.user.nil? && p.default_alias&.sender_count.to_i == 0 && p.default_alias&.name&.include?("@") }
      .filter_map(&:default_alias)
      .uniq(&:__id__)
    if userless_bare_defaults.any?
      public_alias_ids = Alias.where(id: userless_bare_defaults.map(&:id).uniq).publicly_used.pluck(:id).to_set
      userless_bare_defaults.each { |a| a.set_preloaded_publicly_used(public_alias_ids.include?(a.id)) }
    end

    bare_email_defaults = need_check.filter_map(&:default_alias).select { |a| a.name.include?("@") }.uniq(&:__id__)
    if bare_email_defaults.any?
      trusted_alias_ids = Alias.where(id: bare_email_defaults.map(&:id).uniq).trusted_public.pluck(:id).to_set
      bare_email_defaults.each { |a| a.set_preloaded_trusted_public(trusted_alias_ids.include?(a.id)) }
    end

    need_trusted = need_check.select do |p|
      da = p.default_alias
      da.nil? || (da.name.include?("@") && !da.trusted_public? && !(p.user.nil? && da.publicly_used?))
    end
    if need_trusted.any?
      queryable = need_trusted.reject { |p| p.association(:aliases).loaded? && p.aliases.empty? }
      trusted_by_person = if queryable.any?
        Alias.where(person_id: queryable.map(&:id).uniq).trusted_public
             .select("DISTINCT ON (aliases.person_id) aliases.*")
             .order("aliases.person_id, aliases.created_at ASC, aliases.id ASC")
             .index_by(&:person_id)
      else
        {}
      end
      need_trusted.each { |p| p.set_preloaded_earliest_trusted_public_alias(trusted_by_person[p.id]) }

      need_best = need_trusted.select { |p| p.user.nil? && trusted_by_person[p.id].nil? }
      if need_best.any?
        best_by_person = Alias.where(person_id: need_best.map(&:id).uniq).publicly_used
                              .select("DISTINCT ON (aliases.person_id) aliases.*")
                              .order("aliases.person_id, aliases.created_at ASC, aliases.id ASC")
                              .index_by(&:person_id)
        need_best.each { |p| p.set_preloaded_best_public_alias(best_by_person[p.id]) }
      end
    end
  end

  def public_profile?
    return true if default_alias&.sender_count.to_i > 0
    return @preloaded_public_profile if defined?(@preloaded_public_profile)
    return true if association(:aliases).loaded? && aliases.any? { |a| a.sender_count.to_i > 0 }
    return true if association(:contributor_memberships).loaded? && contributor_memberships.any?

    self.class.where(id: id).publicly_visible.exists?
  end

  def best_public_alias
    return @preloaded_best_public_alias if defined?(@preloaded_best_public_alias)
    if association(:aliases).loaded?
      return nil if aliases.empty?
      return aliases.min_by { |a| [ a.created_at, a.id ] } if aliases.all? { |a| a.sender_count.to_i > 0 }
    end

    aliases.publicly_used.order(:created_at, :id).first
  end

  def earliest_trusted_public_alias
    return @preloaded_earliest_trusted_public_alias if defined?(@preloaded_earliest_trusted_public_alias)
    return nil if association(:aliases).loaded? && aliases.empty?

    aliases.trusted_public.order(:created_at, :id).first
  end

  def public_email_alias
    return default_alias if default_alias&.publicly_used?

    best_public_alias
  end

  def public_email
    public_email_alias&.email
  end

  def public_profile_param
    public_email.presence || (public_profile? ? id.to_s : nil)
  end

  def avatar_alias
    default_alias || best_public_alias
  end

  def safe_public_name
    if default_alias.present?
      name = default_alias.name
      if !name.include?("@") || default_alias.trusted_public? || (user.nil? && default_alias.publicly_used?)
        return name
      end
    end

    trusted = earliest_trusted_public_alias
    return trusted.name if trusted

    username = user&.username.presence
    return username if username

    best_public_alias&.name if user.nil?
  end

  def display_alias
    default_alias || aliases.min_by { |a| [ a.created_at, a.id ] }
  end

  def display_name
    safe_public_name || "Unknown"
  end

  def set_preloaded_public_profile(value)
    @preloaded_public_profile = value
  end

  def set_preloaded_best_public_alias(value)
    @preloaded_best_public_alias = value
  end

  def set_preloaded_earliest_trusted_public_alias(value)
    @preloaded_earliest_trusted_public_alias = value
  end

  def reload(*)
    remove_instance_variable(:@preloaded_public_profile) if defined?(@preloaded_public_profile)
    remove_instance_variable(:@preloaded_best_public_alias) if defined?(@preloaded_best_public_alias)
    remove_instance_variable(:@preloaded_earliest_trusted_public_alias) if defined?(@preloaded_earliest_trusted_public_alias)
    @contributor_membership_types = nil
    super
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

  def self.find_public_by_email(email)
    return nil if email.blank? || email.to_s.include?("\0")

    Alias.by_email(email).publicly_used.where.not(person_id: nil).includes(:person).first&.person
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
