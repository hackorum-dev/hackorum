module Outgoing
  class Correction
    def self.refresh!(message, old_date)
      topic = message.topic
      sources = MessageMove.where(message_id: message.id).joins(:topic_merge)
                           .order(:topic_merge_id).pluck(:source_topic_id)
      original = sources.first || topic.id
      topics = Topic.where(id: sources + [ topic.id ]).order(:id).lock.index_by(&:id)
      start = topics.fetch(original)
      if start.created_at == old_date && start.creator_id == message.sender_id && starter?(start, message)
        start.update_column(:created_at, message.created_at)
      end

      sources.each do |id|
        source = topics.fetch(id)
        source.recalculate_participants! if source.merged? && !source.messages.exists?
      end

      MessageBatchVersion.change!(topics.keys)
      MailStatsRefresh.schedule(old_date, message.created_at)
      topic.resync_last_message!
      participant = TopicParticipant.find_by(topic_id: topic.id, person_id: message.sender_person_id)
      if participant
        first, last = topic.messages.where(sender_person_id: message.sender_person_id)
                           .pick(Arel.sql("MIN(created_at), MAX(created_at)"))
        participant.update_columns(first_message_at: first, last_message_at: last)
      end
      FeedEvent.where(message_id: message.id, event_type: FeedEvent::MESSAGE_TYPES)
               .update_all(occurred_at: message.created_at)
    end

    # Ignore older messages that joined this topic in a later merge.
    def self.starter?(topic, message)
      residents = if topic.merged?
        MessageMove.joins(:topic_merge).where(topic_merges: { source_topic_id: topic.id }).select(:message_id)
      else
        topic.messages.select(:id)
      end
      joined = MessageMove.joins(:topic_merge).where(topic_merges: { target_topic_id: topic.id }).select(:message_id)
      !Message.where(id: residents).where.not(id: joined).where("id < ?", message.id).exists?
    end
  end
end
