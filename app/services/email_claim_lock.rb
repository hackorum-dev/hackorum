# frozen_string_literal: true

module EmailClaimLock
  LOCK_NAMESPACE = "email_claim:"

  module_function

  def with_lock(email, target_user: nil)
    normalized = EmailNormalizer.normalize(email)
    raise ArgumentError, "Email is required" if normalized.blank?

    ActiveRecord::Base.uncached do
      ActiveRecord::Base.transaction do
        conn = ActiveRecord::Base.connection
        conn.execute(
          "SELECT pg_advisory_xact_lock(hashtextextended(#{conn.quote(LOCK_NAMESPACE + normalized)}, 0))"
        )

        locked_person_ids = []
        loop do
          alias_person_ids = Alias.by_email(normalized).where.not(person_id: nil).distinct.pluck(:person_id)
          target_person_id = target_user&.reload&.person_id
          needed = (alias_person_ids + [ target_person_id ]).compact.uniq - locked_person_ids
          break if needed.empty?

          Person.where(id: needed).order(:id).lock.pluck(:id)
          locked_person_ids |= needed
        end

        yield normalized
      end
    end
  end
end
