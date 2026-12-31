# frozen_string_literal: true

class PersonMergeService
  class Error < StandardError; end

  Result = Struct.new(:success?, :person_merge, :error, keyword_init: true)

  def initialize(source_person:, target_person:, merged_by:)
    @source_person = source_person
    @target_person = target_person
    @merged_by = merged_by
  end

  def call
    WebDatabaseBudget.write_scope { |authorized| execute(authorized) }
  end

  private def execute(authorized)
    validate!

    moved_alias_ids = []
    person_merge = nil

    ActiveRecord::Base.transaction(requires_new: true) do
      locked_ids = Person.where(id: [ source_person.id, target_person.id ].sort).order(:id).lock.pluck(:id)
      raise Error, "Source person not found" unless locked_ids.include?(source_person.id)
      raise Error, "Target person not found" unless locked_ids.include?(target_person.id)

      if User.where(person_id: source_person.id).exists?
        raise Error, "Source person has a user account. Merge in the other direction, " \
                     "or delete the account first."
      end

      source_person.reload
      target_person.reload
      source_person.aliases.reset
      target_person.aliases.reset

      moved_alias_ids = Alias.where(person_id: source_person.id).pluck(:id)
      counts = move_counts
      authorized.call
      person_merge = create_audit_record!(counts)

      AccessNotice.watch_primary(target_person) do
        target_person.absorb!(source_person)
        target_person.recalculate_default_alias!
      end
    end

    # update_all skips the after_commit hook that normally queues these
    moved_alias_ids.each do |alias_id|
      PersonIdPropagationJob.perform_later(alias_id, target_person.id, source_person.id)
    end

    Result.new(success?: true, person_merge: person_merge)
  rescue Error, Person::AbsorbError => e
    Result.new(success?: false, error: e.message)
  rescue ActiveRecord::RecordInvalid => e
    Result.new(success?: false, error: e.record.errors.full_messages.join(", "))
  end

  def preview
    {
      source: person_summary(source_person),
      target: person_summary(target_person),
      moves: move_counts
    }
  end

  def validation_error
    validate!
    nil
  rescue Error => e
    e.message
  end

  private

  attr_reader :source_person, :target_person, :merged_by

  def validate!
    raise Error, "Source person not found" unless source_person
    raise Error, "Target person not found" unless target_person
    raise Error, "Cannot merge a person into itself" if source_person.id == target_person.id
    raise Error, "User must be an admin" unless merged_by&.admin?

    if User.where(person_id: source_person.id).exists?
      raise Error, "Source person has a user account. Merge in the other direction, " \
                   "or delete the account first."
    end
  end

  def move_counts
    {
      aliases: Alias.where(person_id: source_person.id).count,
      topics: Topic.where(creator_person_id: source_person.id).count,
      messages: Message.where(sender_person_id: source_person.id).count,
      mentions: Mention.where(person_id: source_person.id).count
    }
  end

  def create_audit_record!(counts)
    PersonMerge.create!(
      performed_by: merged_by,
      source_person_id: source_person.id,
      target_person_id: target_person.id,
      source_name: source_person.display_name,
      target_name: target_person.display_name,
      source_emails: Alias.where(person_id: source_person.id).distinct.pluck(:email),
      aliases_moved: counts[:aliases],
      topics_moved: counts[:topics],
      messages_moved: counts[:messages]
    )
  end

  def person_summary(person)
    {
      id: person.id,
      name: person.display_name,
      emails: person.aliases.map(&:email).uniq,
      message_count: person.aliases.sum(&:sender_count),
      user: person.user,
      contributor_badge: person.contributor_badge
    }
  end
end
