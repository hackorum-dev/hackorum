module TopicsHelper
  def triage_bot_note?(note)
    return false unless note.global?

    @triage_bot_id = Triage.bot_user_id unless defined?(@triage_bot_id)
    @triage_bot_id.present? && note.author_id == @triage_bot_id
  end

  MEMBERSHIP_ICONS = [
    [ "core_team", "fa-solid fa-people-group", "Core Team" ],
    [ "committer", "fa-solid fa-code-branch", "Committer" ],
    [ "major_contributor", "fa-solid fa-star", "Major Contributor" ],
    [ "significant_contributor", "fa-solid fa-award", "Significant Contributor" ]
  ].freeze

  def membership_icons_html(person)
    types = person&.contributor_membership_types || []
    icons = MEMBERSHIP_ICONS.select { |type, _, _| types.include?(type) }.map { |_, icon, label| [ icon, label ] }
    icons << [ "fa-solid fa-clock-rotate-left", "Past Contributor" ] if types.intersect?(%w[past_major_contributor past_significant_contributor])
    return nil if icons.empty?

    tag.span(class: "participant-memberships") do
      safe_join(icons.map { |icon, label| tag.span(class: "participant-icon", title: label) { tag.i(class: icon) } })
    end
  end

  # Replaces app/views/topics/_participant_row.html.slim
  def participant_alias(participant)
    participant[:alias] || participant[:person]&.aliases&.order(sender_count: :desc, id: :asc)&.first
  end

  def participant_row_html(participant:, avatar_size: 40, tooltip: nil)
    alias_record = participant_alias(participant)
    return nil unless alias_record

    person = participant[:person] || alias_record.person
    message_count = participant[:message_count]
    last_at = participant[:last_at]

    tooltip_parts = []
    tooltip_parts << pluralize(message_count, "message") if message_count
    tooltip_parts << "last #{smart_time_display(last_at)}" if last_at
    role_label = person&.contributor_badge
    tooltip_parts << role_label if role_label
    tooltip = tooltip || (tooltip_parts.any? ? tooltip_parts.join(", ") : alias_record.name)

    avatar_classes = [ "participant-avatar" ]

    membership_types = person&.contributor_membership_types || []

    name_classes = [ "participant-name-link" ]
    name_classes << "is-committer" if membership_types.include?("committer")

    left = tag.div(class: "participant-left") do
      link_to(person_path(alias_record.email), class: "participant-avatar-link") do
        image_tag(alias_record.gravatar_url(size: avatar_size), class: avatar_classes.join(" "), alt: alias_record.name, title: tooltip)
      end +
      tag.div(class: "participant-details") do
        tag.div(class: "participant-name") do
          link_to(alias_record.name, person_path(alias_record.email), class: name_classes.join(" "), title: tooltip)
        end
      end
    end

    memberships = membership_icons_html(person)

    tag.div(class: "participant-row", title: tooltip) do
      safe_join([ left, memberships ].compact)
    end
  end

  def month_range_label(from, to)
    from, to = [ from.to_date, to.to_date ].minmax
    return from.strftime("%b %Y") if from.year == to.year && from.month == to.month
    return "#{from.strftime('%b')} - #{to.strftime('%b %Y')}" if from.year == to.year
    "#{from.strftime('%b %Y')} - #{to.strftime('%b %Y')}"
  end

  def short_name_list(names, limit: 2)
    shown = names.first(limit).join(", ")
    names.size > limit ? "#{shown} +#{names.size - limit}" : shown
  end

  # Replaces app/views/topics/_avatar_list.slim
  def avatar_list_html(participants:, total_participants:)
    avatars = tag.div(class: "participants-avatars") do
      avatar_tags = participants.filter_map do |participant|
        alias_record = participant_alias(participant)
        next unless alias_record

        person = participant[:person] || alias_record.person
        message_count = participant[:message_count]
        last_at = participant[:last_at]

        tooltip_parts = [ alias_record.name ]
        tooltip_parts << pluralize(message_count, "message") if message_count
        tooltip_parts << "last #{smart_time_display(last_at)}" if last_at
        role_label = person&.contributor_badge
        tooltip_parts << role_label if role_label
        badge_text = tooltip_parts.join(", ")

        css_classes = [ "participant-avatar" ]
        css_classes << "is-core-team" if person&.core_team?
        css_classes << "is-committer" if !person&.core_team? && person&.committer?
        css_classes << "is-major-contributor" if !person&.core_team? && !person&.committer? && person&.major_contributor?
        css_classes << "is-significant-contributor" if !person&.core_team? && !person&.committer? && !person&.major_contributor? && person&.significant_contributor?
        css_classes << "is-past-contributor" if person&.past_contributor?

        link_to(person_path(alias_record.email), class: "participant-avatar-link") do
          image_tag(alias_record.gravatar_url(size: 32), class: css_classes.join(" "), alt: alias_record.name, title: badge_text)
        end
      end

      overflow = if total_participants > participants.count
        tag.span("+#{total_participants - participants.count}", class: "participants-count")
      end

      safe_join(avatar_tags) + (overflow || "".html_safe)
    end

    tag.div(class: "participants") { avatars }
  end

  # Replaces app/views/topics/_note_icon.html.slim
  def note_icon_html(topic:, count:)
    count = count.to_i
    classes = [ "topic-icon", "activity-note", "slot-note" ]
    classes << "is-hidden" unless count.positive?
    tooltip_label = count.positive? ? "Notes: #{count}" : "Notes"

    tag.div(
      class: classes.join(" "),
      id: dom_id(topic, "notes"),
      title: tooltip_label,
      data: { controller: "hover-popover", hover_popover_delay_value: "200", action: "mouseenter->hover-popover#show mouseleave->hover-popover#scheduleHide" }
    ) do
      icon = tag.i(class: "fa-solid fa-note-sticky")
      badge = count.positive? ? tag.span(count, class: "topic-icon-badge") : nil
      safe_join([ icon, badge ].compact)
    end
  end

  # Replaces app/views/topics/_star_icon.html.slim
  def star_icon_html(topic:, star_data:)
    star_data = star_data || {}
    starred_by_me = star_data[:starred_by_me] || false
    team_starrers = star_data[:team_starrers] || []
    total_count = (starred_by_me ? 1 : 0) + team_starrers.size

    classes = [ "topic-icon", "activity-star", "slot-star" ]
    classes << "is-hidden" if total_count.zero?
    classes << "is-starred" if starred_by_me
    icon_class = starred_by_me ? "fa-solid fa-star" : "fa-regular fa-star"

    tag.div(
      class: classes.join(" "),
      id: dom_id(topic, "stars"),
      data: { controller: "hover-popover", hover_popover_delay_value: "200", action: "mouseenter->hover-popover#show mouseleave->hover-popover#scheduleHide" }
    ) do
      parts = [ tag.i(class: icon_class) ]
      parts << tag.span(total_count, class: "topic-icon-badge") if total_count > 2

      if starred_by_me || team_starrers.any?
        hover_rows = []
        if starred_by_me
          my_alias = current_user.person&.default_alias || current_user.aliases&.first
          if my_alias
            participant_stub = { alias: my_alias }
            role_label = my_alias.contributor_badge || "User"
            hover_rows << participant_row_html(participant: participant_stub, avatar_size: 32, tooltip: "#{my_alias.name} (#{role_label})")
          end
        end
        team_starrers.each do |alias_record|
          participant_stub = { alias: alias_record }
          role_label = alias_record.contributor_badge || "User"
          hover_rows << participant_row_html(participant: participant_stub, avatar_size: 32, tooltip: "#{alias_record.name} (#{role_label})")
        end
        parts << tag.div(
          class: "topic-icon-hover",
          data: { hover_popover_target: "popover", action: "mouseenter->hover-popover#show mouseleave->hover-popover#scheduleHide" }
        ) { safe_join(hover_rows.compact) }
      end

      safe_join(parts)
    end
  end

  def ignore_icon_html(topic:, ignored:)
    ignored = ignored || false
    path = ignored ? unignore_topic_path(topic) : ignore_topic_path(topic)
    method = ignored ? :delete : :post
    icon_class = ignored ? "fa-solid fa-eye-slash" : "fa-regular fa-eye-slash"
    classes = [ "topic-icon", "activity-ignore", "topic-title-ignore" ]
    classes << "is-ignored" if ignored

    link_to path,
      method: method,
      data: { turbo_method: method, turbo_stream: true },
      class: classes.join(" "),
      title: ignored ? "Unignore" : "Ignore",
      id: dom_id(topic, "ignore_button") do
      tag.i(class: icon_class)
    end
  end

  # Replaces app/views/topics/_participation_icon.html.slim
  def participation_icon_html(topic:, participation:)
    participation = participation || {}
    classes = [ "topic-icon", "activity-team" ]
    classes << "is-mine" if participation[:mine]
    classes << "is-hidden" unless participation[:mine] || participation[:team]
    aliases = participation[:aliases] || []
    count = aliases.size

    tag.div(
      class: classes.join(" "),
      id: dom_id(topic, "participation"),
      data: { controller: "hover-popover", hover_popover_delay_value: "200", action: "mouseenter->hover-popover#show mouseleave->hover-popover#scheduleHide" }
    ) do
      parts = [ tag.i(class: "fa-solid fa-user-group") ]
      parts << tag.span(count, class: "topic-icon-badge") if count > 1

      if aliases.any?
        hover_rows = aliases.map do |alias_record|
          participant_stub = { alias: alias_record }
          role_label = alias_record.contributor_badge || "User"
          participant_row_html(participant: participant_stub, avatar_size: 32, tooltip: "#{alias_record.name} (#{role_label})")
        end
        parts << tag.div(
          class: "topic-icon-hover",
          data: { hover_popover_target: "popover", action: "mouseenter->hover-popover#show mouseleave->hover-popover#scheduleHide" }
        ) { safe_join(hover_rows.compact) }
      end

      safe_join(parts)
    end
  end

  # Replaces app/views/topics/_team_readers_icon.html.slim
  def team_readers_icon_html(topic:, readers:)
    count = readers&.size.to_i
    classes = [ "topic-icon", "activity-team-read", "slot-team" ]
    classes << "is-hidden" if count.zero?

    tag.div(
      class: classes.join(" "),
      id: dom_id(topic, "team_readers"),
      data: { controller: "hover-popover", hover_popover_delay_value: "200", action: "mouseenter->hover-popover#show mouseleave->hover-popover#scheduleHide" }
    ) do
      parts = [ tag.i(class: "fa-solid fa-users") ]

      if count.positive?
        parts << tag.span(count, class: "topic-icon-badge")

        hover_rows = readers.filter_map do |reader|
          alias_record = reader[:user]&.person&.default_alias || reader[:user]&.aliases&.first
          next unless alias_record

          participant_stub = { alias: alias_record }
          role_label = alias_record.contributor_badge || "User"
          participant_row_html(participant: participant_stub, avatar_size: 32, tooltip: "#{alias_record.name} (#{reader[:status]}, #{role_label})")
        end
        parts << tag.div(
          class: "topic-icon-hover",
          data: { hover_popover_target: "popover", action: "mouseenter->hover-popover#show mouseleave->hover-popover#scheduleHide" }
        ) { safe_join(hover_rows) }
      end

      safe_join(parts)
    end
  end

  def mailing_list_badges_html(mailing_lists, extra_class: nil)
    return "".html_safe if mailing_lists.blank?

    badges = mailing_lists.map do |ml|
      tag.span(ml.display_name, class: "mailing-list-badge", title: ml.identifier)
    end

    tag.span(class: [ "mailing-list-badges", extra_class ].compact.join(" ")) { safe_join(badges) }
  end

  def topic_title_link(topic)
    if user_signed_in? && current_user.open_threads_at_first_unread?
      topic_path(topic, anchor: "first-unread")
    else
      topic_path(topic)
    end
  end

  def visited_topic_attrs(topic)
    return {} unless user_signed_in?

    {
      "data-controller" => "visited-topic",
      "data-visited-topic-id-value" => topic.id
    }
  end

  def topic_states_attrs
    return {} unless user_signed_in?

    {
      "data-controller" => "topic-states",
      "data-topic-states-url-value" => row_states_topics_path
    }
  end

  def topics_table_class
    classes = [ "topics-table" ]

    if user_signed_in?
      classes << "has-personal-icons"
      classes << "has-team-icons" if current_user.team_ids.any?
    end

    classes.join(" ")
  end

  # [[label, [[kind, item]]]], kind :message, :commit or :agentic_review, in time order
  def timeline_days(messages, commits, by_week:, reviews: [])
    entries = messages.map { |m| [ :message, m, m.created_at ] } +
              commits.filter_map { |c| [ :commit, c, c[:committed_at] ] if c[:committed_at] } +
              reviews.map { |r| [ :agentic_review, r, r.reviewed_at ] }
    entries = entries.each_with_index.sort_by { |(_, _, at), i| [ at, i ] }.map(&:first)
    entries.chunk_while { |a, b| timeline_day_key(a[2], by_week) == timeline_day_key(b[2], by_week) }.map do |chunk|
      at = chunk.first[2]
      label = by_week ? "Week of #{at.to_date.beginning_of_week.strftime('%-d %b %Y')}" : at.strftime("%a %-d %b %Y")
      [ label, chunk.map { |kind, item, _| [ kind, item ] } ]
    end
  end

  def timeline_day_key(at, by_week)
    by_week ? at.to_date.beginning_of_week : at.to_date
  end
end
