module BugsHelper
  def bug_visibility
    @bug_visibility ||= Bugs::Visibility.new(current_user)
  end

  BUG_VERDICT_LABELS = {
    "confirmed_bug" => "Confirmed bug", "already_fixed" => "Already fixed", "likely_not_a_bug" => "Not a bug",
    "needs_info" => "Needs info", "multi_report" => "Multiple bugs"
  }.freeze
  BUG_STEP_LABELS = {
    "commitfest" => "in commitfest", "patch" => "patch posted", "discussed" => "discussed, no patch", "no_reply" => "no reply"
  }.freeze
  BUG_CLOSURE_LABELS = { "fixed" => "fixed", "closed" => "closed", "likely_closed" => "most likely closed" }.freeze
  BUG_REVIEW_LABELS = {
    "unreviewed" => "LLM only", "once" => "checked by 1 person", "reviewed" => "checked by 2+", "stale" => "changed since checked"
  }.freeze
  BUG_STEP_CLASSES = { "commitfest" => "is-r1", "patch" => "is-r2", "discussed" => "is-r3", "no_reply" => "is-r4" }.freeze

  def bug_triage_path(topic)
    topic_path(topic, triage: "open")
  end

  def bug_user_agrees?(state, user)
    WikiEdit.domain("bug").where(topic_id: state.topic_id).endorsing_since(state.edited_at).exists?(user_id: user.id)
  end

  def bug_filter_link(label, count, filter, changes)
    link_to bugs_path(filter.with(changes)), class: "bug-count-link" do
      safe_join([ content_tag(:span, label), content_tag(:strong, number_with_delimiter(count)) ], " ")
    end
  end

  def bug_chip_value(key, value)
    key == "evidence" ? triage_evidence(value) : triage_words(value)
  end

  def bug_bar_width(count, max)
    return "0%" if max.to_i <= 0

    "#{(count.to_f * 100 / max).round(1).clamp(0, 100)}%"
  end

  # segments: [[count, css class, filter changes]]
  def bug_hbar(label, count, max, filter, changes, segments: [ [ count, nil, changes ] ])
    path = bugs_path(filter.with(changes))
    track = tag.div(class: "bug-track") do
      safe_join(segments.reject { |n, _, _| n.to_i.zero? }.map do |n, css, seg|
        link_to "", bugs_path(filter.with(seg)), class: [ "bug-seg", css ].compact.join(" "),
                style: "width: #{bug_bar_width(n, max)}", title: number_with_delimiter(n), aria: { label: "#{label}: #{n}" }
      end)
    end
    tag.div(class: "bug-hbar") do
      safe_join([ link_to(label, path, class: "bug-hbar-label"), track, link_to(number_with_delimiter(count), path, class: "bug-hbar-n") ])
    end
  end

  def bug_check_group(filter, label, key, options)
    bug_choice_group(label, options) do |value|
      check_box_tag("#{key}[]", value, filter.selected?(key, value), id: nil, data: { action: "change->debounced-submit#submit" })
    end
  end

  def bug_radio_group(filter, label, key, options)
    current = filter.to_h[key].to_s
    bug_choice_group(label, options) do |value|
      radio_button_tag(key, value, current == value, id: nil, data: { action: "change->debounced-submit#submit" })
    end
  end

  def bug_choice_group(label, options)
    tag.fieldset(class: "filters-group bug-choices") do
      safe_join([ tag.legend(label, class: "filters-group-label") ] + options.map do |text, value|
        tag.label(safe_join([ yield(value), tag.span(text) ]), class: "bug-choice")
      end)
    end
  end

  def bug_month(key)
    Date.strptime(key, "%Y-%m").strftime("%b %Y")
  end

  def bug_monthly_chart(monthly)
    {
      categories: monthly[:categories].map { |m| bug_month(m) },
      series: [ { label: "reported", values: monthly[:reported], slot: 0 }, { label: "closed", values: monthly[:closed], slot: 1 } ],
      open: monthly[:open]
    }
  end

  def bug_running_chart(cumulative)
    categories = cumulative[:categories]
    {
      categories: categories.map { |m| bug_month(m) },
      series: [
        { label: "closed", values: cumulative[:closed], slot: 1 },
        { label: "most likely closed", values: cumulative[:likely_closed], gray: true },
        { label: "open", values: cumulative[:open], slot: 0 }
      ],
      open: categories.map.with_index { |_, i| i == categories.size - 1 }
    }
  end

  def bug_fix_state(state)
    BUG_CLOSURE_LABELS[state.closure_state] || BUG_STEP_LABELS.fetch(state.furthest_step, state.furthest_step)
  end

  def bug_waiting(state)
    return "-" unless state.closure_state == "open"

    distance_of_time_in_words(state.reported_at || state.topic.created_at, Time.current)
  end

  def bug_triage_badge(state)
    label, css =
      case state.review_state
      when "unreviewed" then [ "LLM only", "is-none" ]
      when "stale" then [ "changed since checked", nil ]
      else [ "checked by #{state.endorsement_count}", "is-checked" ]
      end
    tag.span(label, class: [ "bug-badge", css ].compact.join(" "))
  end

  def bug_endorsers(state)
    User.where(id: WikiEdit.domain("bug").where(topic_id: state.topic_id).endorsing_since(state.edited_at).select(:user_id)).order(:username).to_a
  end

  def bug_review_status(state, endorsers)
    return "LLM triage, not checked yet" unless state.human

    names = ->(users) { users.map { |u| wiki_user_name(u) }.join(", ") }
    if state.review_state == "stale"
      before = WikiEdit.domain("bug").where(topic_id: state.topic_id).endorsing_since(nil)
      before = before.where("wiki_edits.created_at < ?", state.edited_at) if state.edited_at
      checkers = User.where(id: before.select(:user_id)).order(:username).to_a
      return checkers.any? ? "Changed since #{names.(checkers)} checked it" : "Changed since it was checked"
    end

    editors = []
    if state.edited_at
      rows = WikiEdit.domain("bug").where(topic_id: state.topic_id, kind: "edit").endorsing_since(state.edited_at)
      editors = User.where(id: rows.select(:user_id)).order(:username).to_a
    end
    return "Checked by #{names.(endorsers)}" if editors.empty?

    others = endorsers - editors
    "Edited by #{names.(editors)}#{", checked by #{names.(others)}" if others.any?}"
  end

  def bug_edit_line(edit)
    diff = edit.diff || {}
    line =
      case edit.kind
      when "agree" then "#{bug_actor(edit)} agreed"
      when "edit" then "#{bug_actor(edit)} changed #{bug_field_changes(diff)}"
      when "group" then "#{bug_actor(edit)} #{bug_group_move(diff)}"
      when "link_add" then "#{bug_actor(edit)} linked #{bug_thread_ref(diff['other_topic_id'])}#{bug_relation_suffix(diff['relation'])}"
      when "link_relation"
        "#{bug_actor(edit)} changed the link to #{bug_thread_ref(diff['other_topic_id'])} to #{triage_words(Array(diff['relation']).last)}"
      when "suggestion_dismiss"
        "#{bug_actor(edit)} #{diff['restored'] ? 'restored' : 'dismissed'} the suggestion #{bug_thread_ref(diff['other_topic_id'])}"
      when "link_remove" then "#{bug_actor(edit)} unlinked #{bug_thread_ref(diff['other_topic_id'])}"
      when "llm_rerun" then "LLM re-run: #{bug_field_changes(diff)}"
      when "llm_link" then "LLM linked #{bug_thread_ref(diff['other_topic_id'])} (#{diff['evidence']})"
      when "group_merge" then bug_group_merge(diff)
      when "group_release" then "group released to the bot"
      when "group_auto", "tree_apply" then "area pass #{bug_group_move(diff)}"
      else edit.kind.humanize
      end
    line += " (from #{bug_thread_ref(diff['other_topic_id'], id_only: true)})" unless edit.endorses || diff["other_topic_id"].blank?
    line = "reverted: #{line}" if edit.reverted_edit_id
    line
  end

  private

  def bug_actor(edit)
    wiki_user_name(edit.user)
  end

  def bug_relation_suffix(relation)
    relation.is_a?(String) ? " as #{triage_words(relation)}" : ""
  end

  BUG_TEXT_NAMES = { "summary" => "the summary", "impact_note" => "the impact explanation" }.freeze

  def bug_field_changes(diff)
    text = BUG_TEXT_NAMES.filter_map { |field, name| name if diff[field].is_a?(Array) }.join(" and ")
    fields = diff.except(*BUG_TEXT_NAMES.keys).filter_map do |field, change|
      next unless change.is_a?(Array) && change.size == 2

      if field == "affected_versions"
        added = Array(change[1]) - Array(change[0])
        removed = Array(change[0]) - Array(change[1])
        "versions #{(added.map { |v| "+#{v}" } + removed.map { |v| "-#{v}" }).join(' ')}"
      else
        "#{field} #{change[0] || 'none'} -> #{change[1] || 'none'}"
      end
    end
    [ text.presence, *fields ].compact.join(", ")
  end

  def bug_group_name(id)
    return unless id

    @bug_group_names ||= {}
    @bug_group_names.fetch(id) { @bug_group_names[id] = FeatureGroup.find_by(id: id)&.name }
  end

  def bug_group_move(diff)
    from, to = diff["feature_group_id"]
    line = "moved it to #{bug_group_name(to) || 'no group'}"
    line += " (was #{bug_group_name(from)})" if bug_group_name(from)
    line
  end

  def bug_group_merge(diff)
    from, to = diff["feature_group_id"]
    "group #{bug_group_name(from) || from} merged into #{bug_group_name(to) || to}"
  end

  def bug_thread_ref(topic_id, id_only: false)
    return "a hidden thread" unless topic_id && bug_visibility.visible?(topic_id)

    @bug_topics ||= {}
    topic = @bug_topics.fetch(topic_id) { @bug_topics[topic_id] = Topic.find_by(id: topic_id) }
    return "a hidden thread" unless topic

    id_only ? "##{topic.id}" : "##{topic.id} #{topic.title}"
  end
end
