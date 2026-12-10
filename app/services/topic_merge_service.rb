# frozen_string_literal: true

class TopicMergeService
  class Error < StandardError; end

  Result = Struct.new(:success?, :topic_merge, :error, keyword_init: true)
  COMMIT_LINK_RANK = { "trailer" => 3, "triage" => 2, "llm" => 1 }.freeze

  def initialize(source_topic:, target_topic:, merged_by:, merge_reason: nil, automatic: false)
    @source_topic = source_topic
    @target_topic = target_topic
    @merged_by = merged_by
    @merge_reason = merge_reason
    @automatic = automatic
  end

  def call
    ActiveRecord::Base.transaction do
      lock_topics!
      validate!
      drop_claimed_lineage_runs!
      topic_merge = create_audit_record!
      record_message_moves!(topic_merge)
      move_messages!
      source_bot_note_ids = Classify::TopicMerge.bot_note_ids(source_topic)
      source_triage_note_ids = Triage::TopicMerge.bot_note_ids(source_topic)
      move_notes!
      merge_stars!
      merge_ignores!
      merge_awareness!
      merge_read_ranges!
      move_commitfest_links!
      move_drafts!
      move_commit_links!
      Classify::TopicMerge.call(source: source_topic, target: target_topic, source_bot_note_ids:)
      Triage::TopicMerge.call(source: source_topic, target: target_topic, source_bot_note_ids: source_triage_note_ids)
      Bugs::TopicMerge.call(source: source_topic, target: target_topic)
      move_patch_branches!
      move_lineage!
      copy_mailing_lists!
      mark_source_merged!
      recalculate_target_stats!

      Result.new(success?: true, topic_merge: topic_merge)
    end
  rescue Error => e
    Result.new(success?: false, error: e.message)
  rescue ActiveRecord::RecordInvalid => e
    Result.new(success?: false, error: e.record.errors.full_messages.join(", "))
  end

  def preview
    {
      source: topic_summary(source_topic),
      target: topic_summary(target_topic),
      result: merged_preview
    }
  end

  private

  attr_reader :source_topic, :target_topic, :merged_by, :merge_reason

  # a concurrent merge of either topic waits here and then sees the result.
  # Id order, so A->B and B->A do not deadlock. Bug states before classification
  # states, the order review takes them in
  def lock_topics!
    topics = [ source_topic, target_topic ].compact.uniq(&:id).sort_by(&:id)
    topics.each(&:lock!)
    BugState.where(topic_id: topics.map(&:id)).order(:topic_id).lock.to_a
  end

  def validate!
    raise Error, "Source topic not found" unless source_topic
    raise Error, "Target topic not found" unless target_topic
    raise Error, "Cannot merge topic into itself" if source_topic.id == target_topic.id
    raise Error, "Source topic has already been merged" if source_topic.merged?
    raise Error, "Target topic has been merged into another topic" if target_topic.merged?
    raise Error, "User must be an admin" unless @automatic || merged_by&.admin?
  end

  def create_audit_record!
    TopicMerge.create!(
      source_topic: source_topic,
      target_topic: target_topic,
      merged_by: merged_by,
      merge_reason: merge_reason
    )
  end

  def record_message_moves!(topic_merge)
    source_topic.messages.find_each do |message|
      MessageMove.create!(topic_merge: topic_merge, message: message)
    end
  end

  def move_messages!
    Message.where(topic_id: source_topic.id).update_all(topic_id: target_topic.id)
  end

  def move_notes!
    Note.where(topic_id: source_topic.id).update_all(topic_id: target_topic.id)
  end

  def merge_stars!
    existing_star_user_ids = TopicStar.where(topic: target_topic).pluck(:user_id).to_set

    TopicStar.where(topic: source_topic).find_each do |star|
      if existing_star_user_ids.include?(star.user_id)
        star.destroy!
      else
        star.update!(topic: target_topic)
      end
    end
  end

  def merge_awareness!
    source_awareness = ThreadAwareness.where(topic: source_topic).index_by(&:user_id)
    target_awareness = ThreadAwareness.where(topic: target_topic).index_by(&:user_id)

    source_awareness.each do |user_id, source_record|
      target_record = target_awareness[user_id]

      if target_record
        # Keep the higher awareness level
        if source_record.aware_until_message_id > target_record.aware_until_message_id
          target_record.update!(
            aware_until_message_id: source_record.aware_until_message_id,
            aware_at: [ source_record.aware_at, target_record.aware_at ].max
          )
        end
        source_record.destroy!
      else
        source_record.update!(topic: target_topic)
      end
    end
  end

  def merge_read_ranges!
    source_ranges = MessageReadRange.where(topic: source_topic)

    source_ranges.find_each do |range|
      MessageReadRange.add_range(
        user: User.find(range.user_id),
        topic: target_topic,
        start_id: range.range_start_message_id,
        end_id: range.range_end_message_id
      )
      range.destroy!
    end
  end

  def move_commitfest_links!
    existing_patch_ids = CommitfestPatchTopic.where(topic: target_topic).pluck(:commitfest_patch_id).to_set

    CommitfestPatchTopic.where(topic: source_topic).find_each do |link|
      if existing_patch_ids.include?(link.commitfest_patch_id)
        link.destroy!
      else
        link.update!(topic: target_topic)
      end
    end
  end

  def move_drafts!
    OutgoingDraft.where(topic_id: source_topic.id).update_all(topic_id: target_topic.id)
  end

  # an ignore of the source must not hide a thread the user stars
  def merge_ignores!
    settled = TopicIgnore.where(topic: target_topic).pluck(:user_id) +
              TopicStar.where(topic: target_topic).pluck(:user_id)
    TopicIgnore.where(topic: source_topic, user_id: settled).delete_all
    TopicIgnore.where(topic: source_topic).update_all(topic_id: target_topic.id)
  end

  def move_commit_links!
    target_links = CommitTopic.where(topic_id: target_topic.id).index_by(&:commit_id)

    CommitTopic.where(topic_id: source_topic.id).find_each do |link|
      kept = target_links[link.commit_id]
      if kept.nil?
        link.update_columns(topic_id: target_topic.id)
        next
      end

      if COMMIT_LINK_RANK.fetch(link.source, 0) > COMMIT_LINK_RANK.fetch(kept.source, 0)
        kept.update_columns(source: link.source, external_message_id: link.external_message_id,
                            confidence: link.confidence)
      end
      link.delete
    end

    fixes_refs = TopicLink.where(kind: "fixes", ref_type: "Commit")
                          .where(topic_id: source_topic.id).or(TopicLink.where(kind: "fixes", ref_type: "Commit", other_topic_id: source_topic.id))
                          .distinct.pluck(:ref_id)
    TopicLinks.repoint!(from: source_topic, to: target_topic)
    TopicLink.where(topic_id: source_topic.id).or(TopicLink.where(other_topic_id: source_topic.id)).delete_all
    merged_commit_ids = CommitTopic.where(topic_id: target_topic.id).pluck(:commit_id)
    TopicLinks.sync_commits!(merged_commit_ids)
    TopicLinks.sync_fixes!(merged_commit_ids | fixes_refs)
    Topic.refresh_commit_aggregates!([ source_topic.id, target_topic.id ])
  end

  # Rows follow their message. Same rule as the orchestrator after a push:
  # only the newest patchset of the thread retires the others.
  def move_patch_branches!
    PatchBranch.where(topic_id: source_topic.id).update_all(topic_id: target_topic.id)

    newest = Message.where(topic_id: target_topic.id, is_patch_submission: true)
                    .order(created_at: :desc, id: :desc).pick(:id)
    row = newest && PatchBranch.current.pushed.find_by(message_id: newest)
    return unless row

    PatchBranch.current.where(topic_id: target_topic.id).where.not(id: row.id)
               .update_all(superseded_by_id: row.id)
  end

  # a claimed run's bundle saw one side only, and a full run replaces the
  # thread's llm links with its own set. Its result upload gets a 404; the
  # queue picks the merged thread again
  def drop_claimed_lineage_runs!
    PatchsetRun.where(topic_id: [ source_topic.id, target_topic.id ], status: %w[claimed running]).destroy_all
  end

  # the lineage queue sees the moved patch mail as new and reruns the thread
  def move_lineage!
    [ PatchsetRun, PatchsetLineage, CommitVerdict, PatchsetPair ].each do |model|
      model.where(topic_id: source_topic.id).update_all(topic_id: target_topic.id)
    end
    CommitPerson.llm.where(topic_id: source_topic.id).update_all(topic_id: target_topic.id)
    LineageRecheck.open.where(topic_id: source_topic.id,
                              commit_id: LineageRecheck.open.where(topic_id: target_topic.id).select(:commit_id)).delete_all
    LineageRecheck.where(topic_id: source_topic.id).update_all(topic_id: target_topic.id)
  end

  def copy_mailing_lists!
    list_ids = TopicMailingList.where(topic: source_topic).pluck(:mailing_list_id)
    return if list_ids.empty?

    now = Time.current
    TopicMailingList.upsert_all(
      list_ids.map { |id| { topic_id: target_topic.id, mailing_list_id: id, created_at: now, updated_at: now } },
      unique_by: :idx_topic_mailing_lists_unique, on_duplicate: :skip
    )
    Topic.refresh_hidden_by_default!(target_topic.id)
  end

  # the slug follows the thread unless the target has its own. Cleared on the
  # source first: the unique index would reject the move otherwise
  def mark_source_merged!
    slug = source_topic.slug
    source_topic.update!(merged_into_topic: target_topic, slug: nil)
    target_topic.update!(slug: slug) if slug && target_topic.slug.nil?
  end

  def recalculate_target_stats!
    target_topic.update_column(:has_attachments, true) if source_topic.has_attachments? && !target_topic.has_attachments?
    target_topic.recalculate_participants!
    source_topic.recalculate_participants!
  end

  def topic_summary(topic)
    messages = topic.messages
    participants = topic.topic_participants.includes(person: :default_alias)

    {
      id: topic.id,
      title: topic.title,
      message_count: topic.message_count,
      participant_count: topic.participant_count,
      first_message_at: messages.minimum(:created_at),
      last_message_at: topic.last_message_at,
      participants: participants.order(message_count: :desc).limit(5).map do |tp|
        {
          name: tp.person&.default_alias&.name,
          message_count: tp.message_count
        }
      end
    }
  end

  def merged_preview
    source_msgs = source_topic.messages
    target_msgs = target_topic.messages

    all_first = [ source_msgs.minimum(:created_at), target_msgs.minimum(:created_at) ].compact.min
    all_last = [ source_topic.last_message_at, target_topic.last_message_at ].compact.max

    source_participants = source_topic.topic_participants.pluck(:person_id).to_set
    target_participants = target_topic.topic_participants.pluck(:person_id).to_set
    combined_participants = source_participants | target_participants

    # Find cross-topic replies (messages in source that reply to messages in target or vice versa)
    source_msg_ids = source_topic.message_ids.to_set
    target_msg_ids = target_topic.message_ids.to_set

    cross_topic_replies = source_msgs.where(reply_to_id: target_msg_ids).count +
                          target_msgs.where(reply_to_id: source_msg_ids).count

    {
      total_message_count: source_topic.message_count + target_topic.message_count,
      total_participant_count: combined_participants.size,
      first_message_at: all_first,
      last_message_at: all_last,
      cross_topic_replies: cross_topic_replies,
      notes_to_move: source_topic.notes.count
    }
  end
end
