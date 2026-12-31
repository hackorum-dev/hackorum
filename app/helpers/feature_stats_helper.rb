module FeatureStatsHelper
  KINDS = %w[feature performance bug refactor docs tests-build discussion].freeze
  AVATAR_LIMIT = 5

  def feature_cycle_label(cycle)
    return "#{cycle.label} (last 90 days)" if cycle.key == "last90"

    from = cycle.starts_at.utc
    cycle.ends_at ? "#{cycle.label} (#{from.strftime('%b %Y')} - #{cycle.ends_at.utc.strftime('%b %Y')})" : "#{cycle.label} (since #{from.strftime('%b %-d %Y')})"
  end

  def feature_dash_path(node: @node, tab: nil, **extra)
    feature_dashboard_path({ cycle: @cycle.key, node: node&.slug, tab: tab }.merge(extra).compact)
  end

  def feature_node_path(node)
    node.area? || node.category? ? feature_dash_path(node: node) : feature_group_path(node.slug)
  end

  BUBBLE_METRIC_LABELS = {
    messages: "Feature messages", threads: "Threads", people: "People", committers: "Committers",
    commits: "Commits", started: "Started this cycle"
  }.freeze

  def feature_bubbles_payload(bubbles)
    {
      metrics: FeatureStats::Dashboard::BUBBLE_METRICS.map { |k| { key: k, label: BUBBLE_METRIC_LABELS.fetch(k) } },
      nodes: bubbles.map { |b| feature_bubble_hash(b) }
    }
  end

  def feature_bubble_hash(bubble)
    node = bubble.node
    url = case bubble.kind
    when "thread" then topic_path(bubble.topic_id)
    when "category", "area" then feature_dash_path(node: node)
    when "group", "direct" then feature_group_path(node.slug)
    end
    {
      id: bubble.key, name: bubble.name, kind: bubble.kind, url: url,
      page_url: (feature_group_path(node.slug) if bubble.kind == "area"),
      metrics: bubble.metrics, children: bubble.children.map { |c| feature_bubble_hash(c) }
    }
  end

  def feature_bug_line(slug, open:, high:, medium:, closed:)
    safe_join([
      "Bugs: ",
      link_to(safe_join([ tag.b(number_with_delimiter(open)), " open" ]), feature_open_bugs_path(slug)),
      " (",
      link_to("#{number_with_delimiter(high)} high", feature_open_bugs_path(slug, impact: "high")),
      ", ",
      link_to("#{number_with_delimiter(medium)} medium", feature_open_bugs_path(slug, impact: "medium")),
      "), ",
      link_to(safe_join([ tag.b(number_with_delimiter(closed)), " closed this cycle" ]), feature_closed_bugs_path(slug))
    ])
  end

  def feature_size_line(box)
    parts = box.sizes.map do |size, n|
      text = "#{number_with_delimiter(n)} #{size}"
      box.node && !box.direct ? link_to(text, feature_dash_path(node: box.node, tab: "all", size: size)) : text
    end
    safe_join([ "Feature threads: ", safe_join(parts, ", ") ])
  end

  def feature_bug_hint(slug, k)
    safe_join([
      link_to("#{number_with_delimiter(k[:open_high])} high", feature_open_bugs_path(slug, impact: "high")),
      ", ",
      link_to("#{number_with_delimiter(k[:open_medium])} medium", feature_open_bugs_path(slug, impact: "medium")),
      "; ",
      link_to("#{number_with_delimiter(k[:closed_bugs])} closed this cycle", feature_closed_bugs_path(slug))
    ])
  end

  def feature_bugs_path(group, **filters)
    bugs_path({ group: group }.merge(filters).compact)
  end

  def feature_open_bugs_path(group, **filters)
    feature_bugs_path(group, verdict: "confirmed_bug", reported: @cycle.key, closure: "open", **filters)
  end

  def feature_closed_bugs_path(group)
    feature_bugs_path(group, fixed: @cycle.key)
  end

  def feature_share(kind_messages, total)
    (Classify::SIZED_KINDS.sum { |k| kind_messages[k].to_i } * 100.0 / total).round
  end

  def feature_kind_bar(kind_messages, total = kind_messages.values.sum)
    return tag.div(class: "fd-kbar") if total.zero?

    tag.div(class: "fd-kbar") do
      safe_join(KINDS.filter_map do |kind|
        n = kind_messages[kind].to_i
        next if n.zero?

        tag.i(class: "k-#{kind}", style: "width: #{(n * 100.0 / total).round(2)}%", title: "#{kind}: #{number_with_delimiter(n)} messages")
      end)
    end
  end

  def feature_kind_legend
    safe_join(KINDS.map { |k| tag.span(k.sub("-", "/"), class: "k-#{k}") })
  end

  def feature_avatars(list, total: list.size)
    items = list.first(AVATAR_LIMIT + 3).filter_map do |person, committer, messages|
      next unless person
      al = person.avatar_alias
      profile_param = person.public_profile_param
      next unless al && profile_param

      display_name = person.display_name
      who = committer ? "#{display_name} (committer)" : display_name
      link_to person_path(profile_param), class: "fd-avatar-link" do
        image_tag(al.gravatar_url(size: 32), class: [ "fd-avatar", ("is-committer" if committer) ].compact.join(" "),
                                              alt: display_name, title: "#{who} - #{pluralize(messages, 'message')} here")
      end
    end
    more = total - items.size
    tag.div(class: "fd-avatars") { safe_join(items + (more > 0 ? [ tag.span("+#{more}", class: "fd-more") ] : [])) }
  end

  def feature_thread_avatars(rows, persons)
    list = rows.map { |r| [ persons[r.person_id], r.committer, r.messages ] }
    feature_avatars(list.first(AVATAR_LIMIT), total: list.size)
  end

  SYSTEM_NAMES = {
    "tree_apply" => "Area pass", "group_auto" => "Area pass", "llm_rerun" => "LLM re-run",
    "group_merge" => "Admin merge", "merge" => "Admin merge", "group_release" => "Released to the bot"
  }.freeze
  MOVE_KINDS = %w[group group_merge group_release group_auto tree_apply].freeze
  HISTORY_DETAIL_LIMIT = 100

  def feature_system_edit?(edit)
    edit.user_id.nil? && !edit.human?
  end

  def feature_edit_actor(edit)
    return edit.user.username if edit.user
    return "Someone" if edit.human?

    SYSTEM_NAMES[edit.kind] || (edit.domain == "classification" ? "LLM classification" : "System")
  end

  def feature_change_line(edit)
    if edit.domain == "tree"
      safe_join([ link_to(edit.feature_group.name, feature_group_path(edit.feature_group.slug)), " - ", feature_group_edit_line(edit) ])
    else
      text = MOVE_KINDS.include?(edit.kind) ? feature_move_text(edit.diff || {}) : edit.kind.humanize.downcase
      safe_join([ link_to(edit.topic.title, topic_path(edit.topic)), " - #{feature_edit_actor(edit)}: #{text}#{' (reverted)' if edit.reverted_edit_id}" ])
    end
  end

  def feature_move_text(diff)
    from, to = diff["feature_group_id"]
    line = to ? "moved to #{feature_node_name(to)}" : "removed from #{feature_node_name(from)}"
    line += " (was #{feature_node_name(from)})" if to && from
    line
  end

  def feature_node_name(id)
    @feature_node_names ||= {}
    @feature_node_names.fetch(id) { @feature_node_names[id] = FeatureGroup.find_by(id: id)&.name || "a removed group" }
  end

  def feature_history_entries(edits, ids: nil, max: 40)
    entries = []
    edits.each do |edit|
      if feature_system_edit?(edit)
        key = [ feature_edit_actor(edit), edit.created_at.utc.to_date ]
        if entries.last && entries.last[:key] == key
          entries.last[:edits] << edit
          next
        end
        entries << { key: key, edits: [ edit ] }
      else
        entries << { edits: [ edit ] }
      end
    end
    entries.first(max).each { |e| e[:summary] = feature_group_summary(e[:edits], ids) if e[:key] && e[:edits].size > 1 }
  end

  def feature_group_summary(edits, ids)
    counts = edits.map { |edit| feature_edit_verb(edit, ids) }.tally
    parts = counts.map do |verb, n|
      threads = "#{n} #{n == 1 ? 'thread' : 'threads'}"
      case verb
      when "placed" then "placed #{threads} here"
      when "moved away" then "moved #{threads} away"
      when "moved" then "moved #{threads}"
      else "#{n} #{n == 1 ? 'change' : 'changes'}"
      end
    end
    "#{feature_edit_actor(edits.first)}, #{edits.first.created_at.utc.strftime('%b %-d')}: #{parts.join(', ')}"
  end

  def feature_edit_verb(edit, ids)
    return "changed" if edit.domain == "tree" || !MOVE_KINDS.include?(edit.kind)
    return "moved" unless ids

    to = Array(edit.diff&.dig("feature_group_id")).last
    ids.include?(to) ? "placed" : "moved away"
  end
end
