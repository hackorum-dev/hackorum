module Bugs
  class Visibility
    def initialize(user)
      @user = user
    end

    def admin?
      !!@user&.admin?
    end

    def states
      admin? ? BugState.all : BugState.where(topic_id: visible_topics)
    end

    def visible?(topic_id)
      return true if admin?

      visible_ids.include?(topic_id.to_i)
    end

    def topic_visible?(topic_id)
      return true if admin?
      return false if topic_id.blank?

      TriageRun.published.where(topic_id:).exists? && !TriageHold.active.where(topic_id:).exists?
    end

    def edits
      return BugEdit.all if admin?

      BugEdit.where(topic_id: visible_topics).where(<<~SQL.squish, visible_topics.reselect(Arel.sql("topic_id::text")))
        bug_edits.diff->>'other_topic_id' IS NULL
        OR bug_edits.diff->>'other_topic_id' IN (?)
      SQL
    end

    private

    def visible_topics
      TriageRun.published.where.not(topic_id: TriageHold.active.select(:topic_id)).select(:topic_id)
    end

    def visible_ids
      @visible_ids ||= visible_topics.distinct.pluck(:topic_id).to_set
    end
  end
end
