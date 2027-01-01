module Bugs
  module TopicMerge
    COPIED = %w[verdict impact effect affected_versions human llm_differs].freeze

    module_function

    def call(source:, target:)
      source_state = BugState.lock.find_by(topic_id: source.id)
      target_state = BugState.lock.find_by(topic_id: target.id)

      if source_state && !target_state
        source_state.update!(topic_id: target.id)
      elsif source_state
        target_state.assign_attributes(source_state.slice(*COPIED)) if source_state.human && !target_state.human
        source_state.destroy!
        target_state.save!
      end
      moved = WikiEdit.where(topic_id: source.id).update_all(topic_id: target.id)

      state = BugState.find_by(topic_id: target.id)
      return unless state

      state.triage_run_id = TriageRun.current(target.id)&.id
      if source_state || moved.positive?
        state.edited_at = Time.current
        Log.recount!(state)
      else
        state.save!
      end
      BotTags.sync!(state) if state.human
    end
  end
end
