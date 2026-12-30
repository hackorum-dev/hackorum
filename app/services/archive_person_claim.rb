# frozen_string_literal: true

module ArchivePersonClaim
  GUARDED_SIGNUP_ALERT = "This archive profile cannot be claimed automatically with this address. " \
                         "Sign up with a currently active mailing-list address, or register with another email " \
                         "and ask an administrator to link your profile."
  GUARDED_LINK_ALERT = "This archive profile cannot be linked automatically with this address. " \
                       "Use a currently active mailing-list address, or ask an administrator to merge " \
                       "your archive profile into your account."
  INACTIVE_USER_CONFLICT_ALERT = "This email is associated with an archive profile that has an inactive " \
                                 "account reference. Please contact an administrator to resolve it."
  ADMIN_INACTIVE_USER_ALERT = "Cannot associate this email because the archive profile has an inactive " \
                              "user reference that must be resolved first."
  ADMIN_GUARDED_PERSON_ALERT = "Cannot associate this email directly because it belongs to a multi-address " \
                               "or contributor archive profile. Use Person Merge (or Person Split if an " \
                               "archive merge was wrong)."

  AdminBlocker = Struct.new(:person, :guarded, :inactive_user_conflict, :contributor_badge, :emails, keyword_init: true)

  module_function

  def matching_other_people(email, exclude_person_id: nil)
    normalized = EmailNormalizer.normalize(email)
    return [] if normalized.blank?

    scope = Alias.by_email(normalized).where.not(person_id: nil)
    scope = scope.where.not(person_id: exclude_person_id) if exclude_person_id
    person_ids = scope.distinct.order(:person_id).pluck(:person_id)
    return [] if person_ids.empty?

    Person.where(id: person_ids).order(:id).to_a
  end

  def read_only_inactive_user_conflict?(person)
    User.where(person_id: person.id)
        .where(
          "users.deleted_at IS NOT NULL OR " \
          "(users.verified_at IS NULL AND EXISTS (SELECT 1 FROM aliases WHERE aliases.user_id = users.id))"
        )
        .exists?
  end

  def active_established_sender?(person, email, now: Time.current)
    normalized = EmailNormalizer.normalize(email)
    return false if normalized.blank?

    person_alias_ids = Alias.where(person_id: person.id).select(:id)
    email_alias_ids = Alias.where(person_id: person.id).by_email(normalized).select(:id)

    max_created_at = now + 1.day
    two_years_ago = now - 2.years
    six_months_ago = now - 6.months

    person_msgs = Message.sent.where(trusted_author: true, sender_id: person_alias_ids)
                         .where("messages.created_at <= ?", max_created_at)
    email_msgs = Message.sent.where(trusted_author: true, sender_id: email_alias_ids)
                        .where("messages.created_at <= ?", max_created_at)
    trusted_email_msgs = email_msgs.where(
      "NOT (messages.created_at < ? AND messages.updated_at > ?)",
      six_months_ago, six_months_ago
    )
    established_email_msgs = trusted_email_msgs.where("messages.updated_at <= ?", six_months_ago)

    email_last_sent_at = trusted_email_msgs.maximum(:created_at)
    return false if email_last_sent_at.nil? || email_last_sent_at < two_years_ago

    person_last_sent_at = person_msgs.maximum(:created_at)
    return false if person_last_sent_at.nil? || email_last_sent_at < person_last_sent_at - 1.year

    email_established_at = established_email_msgs.maximum(:created_at)
    return false if email_established_at.nil?

    other_last_sent_at = person_msgs.where.not(sender_id: email_alias_ids).maximum(:created_at)
    return false if other_last_sent_at.present? && email_established_at < other_last_sent_at - 1.year

    return false unless established_email_msgs.where(created_at: two_years_ago..six_months_ago).exists?

    !recent_dormancy_revival?(trusted_email_msgs, two_years_ago)
  end

  def recent_dormancy_revival?(trusted_email_msgs, two_years_ago)
    conn = ActiveRecord::Base.connection
    trusted_sql = trusted_email_msgs.select(:created_at).to_sql
    cutoff = conn.quote(two_years_ago)
    sql = <<~SQL
      WITH trusted AS (#{trusted_sql}),
      timeline AS (
        SELECT MAX(created_at) AS created_at
        FROM trusted
        WHERE created_at < #{cutoff}
        HAVING MAX(created_at) IS NOT NULL
        UNION ALL
        SELECT created_at
        FROM trusted
        WHERE created_at >= #{cutoff}
      ),
      pairs AS (
        SELECT created_at, LAG(created_at) OVER (ORDER BY created_at ASC) AS prev_at
        FROM timeline
      )
      SELECT EXISTS (
        SELECT 1
        FROM pairs
        WHERE created_at >= #{cutoff}
          AND prev_at IS NOT NULL
          AND created_at > prev_at + INTERVAL '2 years'
      )
    SQL

    ActiveModel::Type::Boolean.new.cast(conn.select_value(sql))
  end

  def read_only_check(email, exclude_person_id: nil, now: Time.current)
    normalized = EmailNormalizer.normalize(email)
    people = matching_other_people(normalized, exclude_person_id: exclude_person_id)

    return :inactive_user_conflict if people.any? { |person| read_only_inactive_user_conflict?(person) }

    people.each do |person|
      next unless person.guarded?
      return :guarded_refused unless active_established_sender?(person, normalized, now: now)
    end

    :ok
  end

  def cleanup_legacy_unverified_users_for_person!(person)
    User.unverified.where(person_id: person.id, deleted_at: nil).find_each do |old_user|
      next if old_user.aliases.exists?

      ActiveRecord::Base.transaction(requires_new: true) do
        UserToken.where(user_id: old_user.id).delete_all
        old_user.destroy!
      end
    rescue ActiveRecord::InvalidForeignKey, ActiveRecord::DeleteRestrictionError => e
      Rails.logger.warn("Legacy unverified user #{old_user.id} cleanup on person #{person.id} failed: #{e.message}")
    end
  end

  def locked_prepare_self_service!(email, exclude_person_id: nil, now: Time.current)
    normalized = EmailNormalizer.normalize(email)
    people = matching_other_people(normalized, exclude_person_id: exclude_person_id)

    return [ :inactive_user_conflict, [] ] if people.any? { |person| read_only_inactive_user_conflict?(person) }

    people.each do |person|
      next unless person.guarded?
      return [ :guarded_refused, [] ] unless active_established_sender?(person, normalized, now: now)
    end

    people.each do |person|
      cleanup_legacy_unverified_users_for_person!(person)
      return [ :inactive_user_conflict, [] ] if User.where(person_id: person.id).exists?
    end

    [ :ok, people ]
  end

  def admin_confirm_blockers(email, exclude_person_id: nil)
    people = matching_other_people(email, exclude_person_id: exclude_person_id)
    people.filter_map do |person|
      guarded = person.guarded?
      inactive_user_conflict = if guarded
        User.where(person_id: person.id).exists?
      else
        read_only_inactive_user_conflict?(person)
      end
      next unless guarded || inactive_user_conflict

      emails = Alias.where(person_id: person.id)
                    .distinct
                    .order(Arel.sql("lower(trim(email))"))
                    .pluck(Arel.sql("lower(trim(email))"))
      AdminBlocker.new(
        person: person,
        guarded: guarded,
        inactive_user_conflict: inactive_user_conflict,
        contributor_badge: person.contributor_badge,
        emails: emails
      )
    end
  end

  def locked_prepare_admin!(email, exclude_person_id: nil)
    people = matching_other_people(email, exclude_person_id: exclude_person_id)
    guarded_people, unguarded_people = people.partition(&:guarded?)

    unguarded_people.each do |person|
      cleanup_legacy_unverified_users_for_person!(person)
    end

    if guarded_people.any? { |p| User.where(person_id: p.id).exists? } ||
       unguarded_people.any? { |p| User.where(person_id: p.id).exists? }
      return [ :inactive_user_conflict, [] ]
    end

    return [ :guarded_refused, [] ] if guarded_people.any?

    [ :ok, unguarded_people ]
  end

  def initialize_default_alias_if_nil!(person, normalized_email)
    return if person.default_alias_id.present?

    email_aliases = Alias.where(person_id: person.id).by_email(normalized_email)
    primary = email_aliases.find_by(primary_alias: true) || email_aliases.order(:id).first
    person.update!(default_alias_id: primary.id) if primary
  end
end
