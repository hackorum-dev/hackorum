# frozen_string_literal: true

# Mail can arrive child first. The child then starts its own topic, with the
# parent's Message-ID kept in reply_to_message_id. This joins the two once the
# parent exists.
class OrphanReplyLinker
  def self.orphans_of(parent)
    return Message.none if parent.message_id.blank?

    Message.where(reply_to_message_id: parent.message_id, reply_to_id: nil).where.not(id: parent.id)
  end

  def self.adopt_for(parent)
    orphans_of(parent).order(:id).select { |child| link(child, parent) }
  end

  def self.link(child, parent)
    return false if child.id == parent.id

    Message.transaction(requires_new: true) do
      lock_topics!(child, parent)
      child.reload(lock: "FOR NO KEY UPDATE")
      parent = Message.uncached { Message.find(parent.id) }
      next false if child.reply_to_id || child.reply_to_message_id != parent.message_id || descends_from?(parent, child)

      child.update_columns(reply_to_id: parent.id)
      merge_topics!(child.topic_id, parent.topic_id) if child.topic_id != parent.topic_id
      true
    end
  rescue ActiveRecord::TransactionRollbackError
    raise
  rescue StandardError => e
    Rails.logger.error("OrphanReplyLinker: message #{child.id} -> #{parent.id} failed: #{e.class}")
    false
  end

  # Linking a sibling may already have moved both replies. A concurrent
  # merge can also move them while we wait for the topic locks.
  def self.lock_topics!(child, parent)
    pair = Message.where(id: [ child.id, parent.id ])
    loop do
      locked = Topic.transaction(requires_new: true) do
        ids = Topic.where(id: pair.select(:topic_id)).order(:id).lock.ids
        raise ActiveRecord::Rollback if Message.uncached { (pair.pluck(:topic_id) - ids).any? }
        true
      end
      return if locked
    end
  end
  private_class_method :lock_topics!

  def self.descends_from?(message, ancestor)
    seen = Set.new
    current_id = message.reply_to_id
    while current_id && seen.add?(current_id)
      return true if current_id == ancestor.id

      current_id = Message.where(id: current_id).pick(:reply_to_id)
    end
    false
  end

  def self.merge_topics!(source_id, target_id)
    result = TopicMergeService.new(
      source_topic: Topic.find(source_id),
      target_topic: Topic.find(target_id),
      merged_by: nil,
      automatic: true,
      merge_reason: "Parent message arrived after its reply"
    ).call
    raise TopicMergeService::Error, result.error unless result.success?
  end
  private_class_method :merge_topics!
end
