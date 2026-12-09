module Bugs
  module Log
    module_function

    def record!(topic_id:, kind:, user: nil, diff: {}, endorses: true, reverted_edit_id: nil)
      BugState.transaction do
        state = BugState.find_by(topic_id: topic_id)
        next unless state

        state.lock!
        edit = BugEdit.create!(topic_id: topic_id, user: user, kind: kind, diff: diff,
                               endorses: endorses, reverted_edit_id: reverted_edit_id)
        if user && BugEdit::HUMAN_KINDS.include?(kind)
          state.edited_at = edit.created_at unless kind == "agree"
          state.human = true if endorses
        end
        recount!(state)
        Notifier.call(edit) if BugEdit::NOTIFY_KINDS.include?(kind) && diff.present?
        edit
      end
    end

    def recount!(state)
      rows = BugEdit.where(topic_id: state.topic_id).endorsing_since(state.edited_at)
      state.endorsement_count = rows.distinct.count(:user_id)
      state.reviewed_at = rows.maximum(:created_at)
      state.save!
      state
    end
  end
end
