module ClassificationsHelper
  KIND_LABELS = { "tests-build" => "tests/build" }.freeze

  def classification_kind_label(kind)
    KIND_LABELS.fetch(kind, kind)
  end

  def classification_summary(state, node)
    parts = [ classification_kind_label(state.kind), state.size, (state.enhancement ? "improvement" : "new" if state.sized?), ("not a bug" if state.not_a_bug && state.kind == "bug") ].compact
    line = parts.join(", ")
    node ? "#{line} - #{node.display_name(' > ')}" : line
  end

  def classification_endorsers(state)
    User.where(id: WikiEdit.domain("classification").where(topic_id: state.topic_id).endorsing_since(state.edited_at).select(:user_id)).order(:username).to_a
  end

  def classification_user_agrees?(state, user)
    WikiEdit.domain("classification").where(topic_id: state.topic_id).endorsing_since(state.edited_at).exists?(user_id: user.id)
  end

  def classification_status(state, endorsers)
    return "Not classified yet" unless state

    names = ->(users) { users.map { |u| wiki_user_name(u) }.join(", ") }
    unless state.human
      at = state.classification_run&.finished_at || state.created_at
      return "LLM classification, #{at.strftime('%b %-d')} - not checked yet"
    end
    return "Checked by #{names.(endorsers)}" if endorsers.any?
    return "Classified by people" unless state.edited_at

    before = WikiEdit.domain("classification").where(topic_id: state.topic_id).endorsing_since(nil).where("wiki_edits.created_at < ?", state.edited_at)
    checkers = User.where(id: before.select(:user_id)).order(:username).to_a
    checkers.any? ? "Changed since #{names.(checkers)} checked it" : "Changed since it was checked"
  end

  def classification_llm_line(run)
    values = Classify::States.values_from_run(run)
    parts = [ classification_kind_label(values["kind"]), values["size"], (values["enhancement"] ? "improvement" : "new" if values["size"]) ].compact
    parts.join(", ")
  end
end
