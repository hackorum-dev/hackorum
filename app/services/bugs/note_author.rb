module Bugs
  # The user who is named next to the note of the triage bot: the note has the
  # current values, and people can change these. Worked out when it is shown.
  module NoteAuthor
    FIELDS = %w[verdict impact summary].freeze
    Author = Struct.new(:user)

    module_function

    # -> nil if nobody is named. The user can be nil, edits outlive their account.
    def for(topic_id, viewer:)
      state = BugState.includes(:triage_run).find_by(topic_id:)
      return unless state&.human && state.triage_run && Visibility.new(viewer).topic_visible?(topic_id)

      changed = changed_fields(state)
      return if changed.empty?

      edit = WikiEdit.domain("bug").where(topic_id:, kind: "edit").where(set_to_current(state, changed))
                     .includes(:user).order(id: :desc).first
      edit && Author.new(edit.user)
    end

    def changed_fields(state)
      run = state.triage_run
      of_run = { "verdict" => run.verdict, "impact" => run.impact, "summary" => Values.text_from_run(run)["summary"] }
      FIELDS.reject { |field| state[field].presence == of_run[field].presence }
    end

    def set_to_current(state, fields)
      fields.map { |field|
        WikiEdit.sanitize_sql_array([ "(wiki_edits.diff->:field IS NOT NULL AND wiki_edits.diff->:field->>1 IS NOT DISTINCT FROM :value)",
                                      { field:, value: state[field] } ])
      }.join(" OR ")
    end
  end
end
