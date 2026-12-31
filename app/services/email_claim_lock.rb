# frozen_string_literal: true

module EmailClaimLock
  LOCK_NAMESPACE = "email_claim:"
  MAX_LOCK_ORDER_RETRIES = 5

  module_function

  # actor: who makes the change, if it is not the target
  def with_lock(email, target_user: nil, actor: nil, &block)
    WebDatabaseBudget.write_scope do |authorized|
      lock_and_check(email, target_user:, actor:) { |normalized| block.call(normalized, authorized) }
    end
  end

  def lock_and_check(email, target_user:, actor:)
    normalized = EmailNormalizer.normalize(email)
    raise ArgumentError, "Email is required" if normalized.blank?

    attempts = 0
    loop do
      attempts += 1
      restarted = false
      result = nil

      ActiveRecord::Base.uncached do
        ActiveRecord::Base.transaction(requires_new: true) do
          conn = ActiveRecord::Base.connection
          conn.execute(
            "SELECT pg_advisory_xact_lock(hashtextextended(#{conn.quote(LOCK_NAMESPACE + normalized)}, 0))"
          )

          # Match TeamRoster / AccountDeletionService order: users before people/tokens/aliases.
          User.lock_accounts(target_user, actor)

          locked_person_ids = []
          max_locked_id = nil
          loop do
            alias_person_ids = Alias.by_email(normalized).where.not(person_id: nil).distinct.pluck(:person_id)
            target_person_id = target_user&.person_id
            needed = ((alias_person_ids + [ target_person_id ]).compact.uniq - locked_person_ids).sort
            break if needed.empty?

            if max_locked_id && needed.first < max_locked_id
              restarted = true
              raise ActiveRecord::Rollback
            end

            locked_ids = Person.where(id: needed).order(:id).lock.pluck(:id)
            if locked_ids.empty?
              restarted = true
              raise ActiveRecord::Rollback
            end

            locked_person_ids |= locked_ids
            max_locked_id = [ max_locked_id, locked_ids.last ].compact.max
          end

          result = yield normalized
        end
      end

      return result unless restarted

      if attempts >= MAX_LOCK_ORDER_RETRIES
        raise ActiveRecord::Deadlocked, "EmailClaimLock exhausted lock-order retries for #{normalized}"
      end
    end
  end
end
