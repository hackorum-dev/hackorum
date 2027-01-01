module ApplicationHelper
  def mailbox_address_label(local_part)
    "#{local_part}@#{MailConfig.domain}"
  end

  def meta_title
    base = if content_for?(:meta_title)
      content_for(:meta_title)
    elsif content_for?(:title)
      safe_join([ content_for(:title), " - Hackorum" ])
    else
      "Hackorum"
    end
    Rails.env.production? ? base : safe_join([ "[DEV] ", base ])
  end

  def meta_description
    "PostgreSQL Hackers Archive"
  end

  def meta_image_url
    "https://hackorum.dev/icon.png"
  end

  def meta_url
    "https://hackorum.dev"
  end

  def meta_type
    "website"
  end

  def twitter_card
    "summary"
  end

  # Smart time display: relative for recent, absolute for old
  def smart_time_display(time)
    return "" if time.nil?

    time_ago = Time.current - time
    same_year = time.year == Time.current.year

    # Less than 7 days: show relative time
    if time_ago < 7.days
      time_ago_in_words(time) + " ago"
    # Same year, older than 7 days: show month and day with time
    elsif same_year
      time.strftime("%b %d, %H:%M")
    # Different year: show full date
    else
      time.strftime("%b %d, %Y")
    end
  end

  def absolute_time_display(time)
    return "" if time.nil?
    time.strftime("%B %d, %Y at %I:%M %p")
  end

  def render_message_body(body, truncated: false)
    QuotedEmailFormatter.new(body.to_s, truncated:).to_html.html_safe
  end

  def message_dom_id(message)
    "message-#{message.id}"
  end

  def message_id_anchor(message)
    return nil if message.message_id.blank?
    "message-id-#{CGI.escape(message.message_id)}"
  end

  # git.postgresql.org gitweb is flaky (502s); the github mirror serves the same shas
  def commit_web_url(sha)
    "https://github.com/postgres/postgres/commit/#{sha}"
  end

  def commitfest_ci_label(summary)
    case summary[:ci_status]
    when "not_processed"
      "Not processed"
    when "needs_rebase"
      "Needs rebase"
    when "score"
      "CI score: #{summary[:ci_score].to_i}/10"
    end
  end

  def commitfest_icon_class(summary)
    return "fa-circle-check" if summary[:committed]
    return "fa-magnifying-glass" if summary[:status] == "Needs review"

    "fa-code-branch"
  end

  def read_visibility_seconds
    5
  end

  def display_name_for_user(user)
    return "Unknown" unless user
    return "Deleted user" if user.deleted_at

    user.person&.safe_public_name || user.username.presence || "User ##{user.id}"
  end

  def wiki_user_name(user)
    user&.username.presence || "someone"
  end

  def nav_user_profile_link(user)
    @nav_user_profile_links ||= {}
    return @nav_user_profile_links[user.id] if @nav_user_profile_links.key?(user.id)

    person = user.person
    Person.preload_public_visibility([ person ]) if person
    @nav_user_profile_links[user.id] = if person&.public_profile?
      link_to person.display_name, person_path(person.public_profile_param), class: "nav-link nav-user"
    else
      link_to display_name_for_user(user), settings_profile_path, class: "nav-link nav-user"
    end
  end

  def menu_label(label)
    return label unless team_invitation_count.positive?
    "#{label}, #{pluralize(team_invitation_count, 'open team invitation')}"
  end

  def note_mention_label(mention)
    mentionable = mention.mentionable
    case mentionable
    when User
      username = mentionable.username.presence || display_name_for_user(mentionable)
      "@#{username}"
    when Team
      "@#{mentionable.name}"
    else
      "@unknown"
    end
  end

  def can_remove_note_mention?(mention, user)
    return false unless user
    mentionable = mention.mentionable

    case mentionable
    when User
      mentionable.id == user.id
    when Team
      mentionable.admin?(user)
    else
      false
    end
  end

  # text, or a hash that has a link too
  def flash_message(message)
    return message unless message.is_a?(Hash)

    message = message.with_indifferent_access
    safe_join([ message[:text], link_to(message[:label], message[:path]) ], " ")
  end

  def flash_icon(type)
    icon_class = case type.to_s
    when "alert"   then "fa-solid fa-triangle-exclamation"
    when "notice"  then "fa-solid fa-check"
    when "warning" then "fa-solid fa-circle-exclamation"
    when "info"    then "fa-solid fa-circle-info"
    end
    return unless icon_class

    content_tag(:i, "", class: icon_class, aria: { hidden: "true" })
  end
end
