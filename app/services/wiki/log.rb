module Wiki
  module Log
    module_function

    def record!(domain:, kind:, topic_id: nil, feature_group_id: nil, user: nil, diff: {}, endorses: true, reverted_edit_id: nil)
      WikiEdit.transaction do
        state = States.for(domain, topic_id: topic_id, feature_group_id: feature_group_id)
        next unless state || domain == "classification"

        state&.lock!
        edit = WikiEdit.create!(domain: domain, topic_id: topic_id, feature_group_id: feature_group_id,
                                user: user, kind: kind, diff: diff, endorses: endorses,
                                reverted_edit_id: reverted_edit_id)
        if state
          if user && edit.human?
            state.edited_at = edit.created_at unless kind == "agree"
            state.human = true if endorses
          end
          recount!(state, domain)
        end
        Notifier.call(edit, domain) if WikiEdit::NOTIFY_KINDS[domain].include?(kind) && diff.present?
        edit
      end
    end

    def recount!(state, domain)
      rows = (domain == "tree" ? rows_for(domain, feature_group_id: state.id) : rows_for(domain, topic_id: state.topic_id))
               .endorsing_since(state.edited_at)
      state.endorsement_count = rows.distinct.count(:user_id)
      state.reviewed_at = rows.maximum(:created_at)
      state.save!
      state
    end

    def rows_for(domain, topic_id: nil, feature_group_id: nil)
      case domain
      when "bug", "classification" then WikiEdit.domain(domain).where(topic_id: topic_id)
      else WikiEdit.domain(domain).where(feature_group_id: feature_group_id)
      end
    end
  end
end
