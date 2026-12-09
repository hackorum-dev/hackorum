module Bugs
  module BotTags
    module_function

    def publish!(run)
      state = BugState.find_by(topic_id: run.topic_id)
      state&.human ? sync!(state) : Triage::Publisher.call(run)
    end

    def sync!(state)
      run = state.triage_run
      return unless run

      tags = Triage::Ingestor.tags_for(run) - Triage::VERDICT_TAGS - Triage::IMPACT_TAGS
      tags << state.verdict.tr("_", "-")
      tags << "impact-#{state.impact}" if state.impact
      Triage::Publisher.call(run, tags: tags, text: state.summary)
    end
  end
end
