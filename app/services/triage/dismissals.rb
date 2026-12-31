module Triage
  module Dismissals
    module_function

    def dismiss_link!(topic_id, other_topic_id, by:, reason: nil)
      raise ArgumentError, "cannot dismiss a topic against itself" if topic_id == other_topic_id

      low, high = TriageLink.pair(topic_id, other_topic_id)
      TriageDismissal.transaction do
        deleted = WebDatabaseBudget.authorized { TriageLink.unlink!(low, high) }
        recorded = record!(topic_id: low, other_topic_id: high, by: by, reason: reason)
        deleted || recorded
      end
    end

    def remove_commit_link!(topic, commit, by:, reason: nil)
      return false unless CommitTopic.triage.exists?(topic_id: topic.id, commit_id: commit.id)

      TriageDismissal.transaction do
        record!(topic_id: topic.id, commit_id: commit.id, by: by, reason: reason)
        WebDatabaseBudget.authorized { drop_commit_links!(topic.id, [ commit.id ]) }
      end
      true
    end

    # for links that came in past the dismissals, as through a topic merge
    def apply!(topic_id)
      dismissed = TriageDismissal.where(topic_id:).where.not(commit_id: nil).select(:commit_id)
      drop_commit_links!(topic_id, CommitTopic.triage.where(topic_id:, commit_id: dismissed).pluck(:commit_id))
      TriageDismissal.where(topic_id:).where.not(other_topic_id: nil).or(TriageDismissal.where(other_topic_id: topic_id))
                     .pluck(:topic_id, :other_topic_id).each { |a, b| TriageLink.unlink!(a, b) }
    end

    def drop_commit_links!(topic_id, commit_ids)
      return if commit_ids.empty?

      CommitTopic.triage.where(topic_id:, commit_id: commit_ids).delete_all
      Topic.refresh_commit_aggregates!([ topic_id ])
      TopicLinks.sync_commits!(commit_ids)
      TopicLinks.sync_fixes!(commit_ids)
    end
    private_class_method :drop_commit_links!

    def record!(by:, reason:, **target)
      TriageDismissal.transaction(requires_new: true) do
        TriageDismissal.create!(target.merge(dismissed_by: by, reason: reason))
      end
      true
    rescue ActiveRecord::RecordNotUnique
      false
    end
    private_class_method :record!
  end
end
