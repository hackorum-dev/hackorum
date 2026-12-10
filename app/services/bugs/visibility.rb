module Bugs
  class Visibility
    def initialize(user)
      @user = user
    end

    def admin?
      !!@user&.admin?
    end

    def states
      admin? ? BugState.listed : BugState.listed.where(topic_id: visible_topics)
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
      return WikiEdit.where(domain: WikiEdit::BUG_STATE_DOMAINS) if admin?

      WikiEdit.where(domain: WikiEdit::BUG_STATE_DOMAINS, topic_id: visible_topics).where(<<~SQL.squish, visible_topics.reselect(Arel.sql("topic_id::text")))
        wiki_edits.diff->>'other_topic_id' IS NULL
        OR wiki_edits.diff->>'other_topic_id' IN (?)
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
