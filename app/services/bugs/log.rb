module Bugs
  module Log
    module_function

    def record!(topic_id:, kind:, user: nil, diff: {}, endorses: true, reverted_edit_id: nil)
      Wiki::Log.record!(domain: "bug", topic_id: topic_id, kind: kind, user: user,
                        diff: diff, endorses: endorses, reverted_edit_id: reverted_edit_id)
    end

    def recount!(state)
      Wiki::Log.recount!(state, "bug")
    end
  end
end
