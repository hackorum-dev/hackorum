module Triage
  class Queue
    PHASES = TriageRun::PHASES

    def self.sweep! = TriageRun.stale_claims.delete_all

    # -> [topic, phase] or nil
    def self.next(phases: PHASES)
      (PHASES & phases).each do |phase|
        topic = phase_scope(phase).first
        return [ topic, phase ] if topic
      end
      nil
    end

    def self.phase_scope(phase)
      raise ArgumentError, "unknown phase #{phase.inspect}" unless PHASES.include?(phase)

      case phase
      when "first"
        scope_topics
          .where("NOT EXISTS (SELECT 1 FROM triage_runs r WHERE r.topic_id = topics.id)")
          .where("NOT EXISTS (SELECT 1 FROM commit_topics ct WHERE ct.topic_id = topics.id)")
          .order(Arel.sql("topics.last_message_at DESC NULLS LAST, topics.id DESC"))
      when "requeue"
        Topic.active
             .joins("JOIN triage_requests q ON q.topic_id = topics.id AND q.triage_run_id IS NULL")
             .where("NOT EXISTS (SELECT 1 FROM triage_runs r WHERE r.topic_id = topics.id AND r.status = 'claimed')")
             .order(Arel.sql("q.created_at, q.id"))
      end
    end

    def self.scope_topics
      bot_id = Classify.bot_user_id
      return Topic.none unless bot_id

      Topic.active
           .where(tag_exists_sql("bug", bot_id))
           .where("NOT #{tag_exists_sql('not-a-bug', bot_id)}")
    end

    def self.counts
      PHASES.to_h do |phase|
        [ phase, { remaining: phase_scope(phase).unscope(:order).count,
                   claimed: TriageRun.claimed.where(phase:).count,
                   done: TriageRun.done.where(phase:).count } ]
      end
    end

    def self.requeue!(topic, by: nil)
      raise ArgumentError, "topic is merged" if topic.merged_into_topic_id

      TriageRequest.open.find_by(topic_id: topic.id) ||
        TriageRequest.create!(topic:, requested_by: by)
    rescue ActiveRecord::RecordNotUnique
      TriageRequest.open.find_by!(topic_id: topic.id)
    end

    # every topic of a deleted run is queued again, so --phase requeue serves exactly them
    def self.requeue_failed!(topic_id = nil, kind: nil)
      runs = TriageRun.where(status: %w[failed timeout])
      runs = runs.where(topic_id:) if topic_id.present?
      runs = runs.where(failure_kind: kind) if kind.present?
      TriageRun.transaction do
        rows = runs.pluck(:id, :topic_id, :created_at)
        ids = rows.map(&:first)
        TriageRequest.where(triage_run_id: ids).delete_all
        TriageLink.where(triage_run_id: ids).update_all(triage_run_id: nil)
        TriageHold.where(triage_run_id: ids).update_all(triage_run_id: nil)
        TriageRun.where(id: ids).delete_all
        failed_at = rows.group_by(&:second).transform_values { |r| r.map(&:third).max }
        # a done or running run after the failure already answered the thread
        answered = TriageRun.where(topic_id: failed_at.keys, status: %w[done claimed]).group(:topic_id).maximum(:created_at)
        again = failed_at.keys.reject { |id| answered[id] && answered[id] > failed_at[id] }
        Topic.active.where(id: again).find_each { |t| requeue!(t) }
        ids.size
      end
    end

    def self.tag_exists_sql(tag, bot_id)
      <<~SQL.squish
        EXISTS (
          SELECT 1 FROM notes n JOIN note_tags nt ON nt.note_id = n.id
          WHERE n.topic_id = topics.id AND n.global AND n.deleted_at IS NULL
            AND n.author_id = #{bot_id.to_i} AND nt.tag = #{Topic.connection.quote(tag)}
        )
      SQL
    end
    private_class_method :tag_exists_sql
  end
end
