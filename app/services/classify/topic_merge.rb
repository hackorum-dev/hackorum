module Classify
  module TopicMerge
    def self.bot_note_ids(topic)
      bot = User.find_by(username: BOT_USERNAME)
      return [] unless bot

      Note.where(topic_id: topic.id, global: true, author_id: bot.id).pluck(:id)
    end

    def self.call(source:, target:, source_bot_note_ids: [])
      if source_bot_note_ids.any? && target_has_other_bot_note?(target, source_bot_note_ids)
        Note.where(id: source_bot_note_ids).destroy_all
      end

      merge_membership(source, target)
      merge_state(source, target)
    end

    def self.merge_state(source, target)
      theirs = ClassificationState.lock.find_by(topic_id: source.id)
      ours = ClassificationState.lock.find_by(topic_id: target.id)
      moved = WikiEdit.where(domain: "classification", topic_id: source.id).update_all(topic_id: target.id)

      if theirs && !ours
        theirs.update!(topic_id: target.id)
        ours = theirs
      elsif theirs
        replaced = theirs.human && !ours.human
        ours.assign_attributes(theirs.slice(*ClassificationState::FIELDS, "human", "llm_differs")) if replaced
        theirs.destroy!
        ours.save!
        BotNote.new(target).write_state!(ours) if replaced
      end
      return unless ours && (theirs || moved.positive?)

      ours.update!(edited_at: Time.current)
      Wiki::Log.recount!(ours, "classification")
    end

    def self.merge_membership(source, target)
      theirs = FeatureGroupTopic.find_by(topic_id: source.id)
      return unless theirs

      ours = FeatureGroupTopic.find_by(topic_id: target.id)
      if ours
        theirs.destroy!
      else
        theirs.update!(topic_id: target.id)
      end
      # runs after the commit links moved
      FeatureGroups::Versions.refresh_isolated!([ theirs.feature_group_id, ours&.feature_group_id ].compact)
    end

    def self.target_has_other_bot_note?(target, moved_ids)
      Note.where(topic_id: target.id, global: true, author_id: Classify.bot_user.id)
          .where.not(id: moved_ids).exists?
    end
  end
end
