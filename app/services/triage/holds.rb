module Triage
  module Holds
    module_function

    def active(topic_id)
      TriageHold.active.where(topic_id:).order(:id).last
    end

    def cleared?(topic_id)
      TriageHold.where(topic_id:, decision: "cleared").exists?
    end

    def decide!(run, result: run.result, mechanical: false)
      topic_id = run.topic_id
      if active(topic_id)
        "security"
      elsif mechanical || (result.dig("security", "is_security") && !cleared?(topic_id))
        TriageHold.create!(topic_id:, reason: "security", triage_run_id: run.id)
        "security"
      end
    end

    def release!(topic, by:)
      decide_hold!(topic, "released", by:) { |now| release_current!(topic, now, by) }
    end

    def clear!(topic, by:)
      decide_hold!(topic, "cleared", by:) do |now|
        TriageRun.where(topic_id: topic.id, held: "security", released_at: nil).update_all(released_at: now, released_by_id: by.id)
        release_current!(topic, now, by)
      end
    end

    def release_current!(topic, now, by)
      current = TriageRun.current(topic.id)
      current.update!(released_at: now, released_by: by) if current&.held && current.released_at.nil?
      current
    end
    private_class_method :release_current!

    def decide_hold!(topic, decision, by:)
      TriageRun.transaction do
        hold = active(topic.id) or raise ArgumentError, "no active hold"
        now = Time.current
        hold.update!(decision:, decided_at: now, decided_by: by)
        WebDatabaseBudget.authorized do
          current = yield(now)
          Bugs::BotTags.publish!(current.reload) if current
        end
      end
    end
    private_class_method :decide_hold!
  end
end
