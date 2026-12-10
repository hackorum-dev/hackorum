module Bugs
  module Seed
    FIELDS = %w[verdict impact effect affected_versions].freeze

    module_function

    # previous: the LLM values before this run, when the run itself was changed in place
    def from_run!(run, previous: nil)
      state = BugState.lock.find_by(topic_id: run.topic_id)
      values = Values.from_run(run)
      text = Values.text_from_run(run)
      return BugState.create!(topic_id: run.topic_id, triage_run_id: run.id, **values.merge(text).symbolize_keys) unless state

      if state.human
        previous ||= (old = state.triage_run_id && TriageRun.find_by(id: state.triage_run_id)) ? Values.from_run(old) : blank_values
        diff = changes(previous, values)
        state.update!(triage_run_id: run.id, llm_differs: state.llm_differs || diff.any?)
        log_rerun(state, diff, run)
        BotTags.sync!(state)
      else
        diff = changes(state.slice(*FIELDS), values)
        state.update!(triage_run_id: run.id, **values.merge(text).symbolize_keys)
        log_rerun(state, diff, run)
      end
      state
    end

    def backfill!
      ids = TriageRun.done.where.not(topic_id: BugState.select(:topic_id)).distinct.pluck(:topic_id)
      ids.sum do |topic_id|
        run = TriageRun.current(topic_id)
        next 0 unless run

        from_run!(run)
        1
      end
    end

    def changes(old, new)
      FIELDS.each_with_object({}) do |field, diff|
        diff[field] = [ old[field], new[field] ] if old[field] != new[field]
      end
    end

    def blank_values
      { "verdict" => nil, "impact" => nil, "effect" => nil, "affected_versions" => [] }
    end

    def log_rerun(state, diff, run)
      return if diff.empty?

      Log.record!(topic_id: state.topic_id, kind: "llm_rerun", diff: diff.merge("triage_run_id" => run.id))
    end
  end
end
