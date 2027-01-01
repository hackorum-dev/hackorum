# frozen_string_literal: true

module ActivitiesHelper
  def activity_type_label(activity)
    case activity.activity_type
    when "topic_message_received"
      subject = activity.subject
      if subject.is_a?(Message)
        "New message from #{subject.sender.name}"
      else
        "Topic message received"
      end
    when "bug_changed"
      "Bug classification changed"
    when "classification_changed"
      "Classification changed"
    when "feature_changed"
      "Feature changed"
    else
      activity.activity_type.humanize
    end
  end

  def activity_link(text, activity)
    link_to text, activity_target_path(activity.subject),
            data: { controller: "activity-link", activity_link_url_value: read_activity_path(activity),
                    action: "click->activity-link#open auxclick->activity-link#open" }
  end

  def activity_target_path(subject)
    case subject
    when Note
      topic_path(subject.topic, anchor: subject.message_id ? message_dom_id(subject.message) : "thread-notes")
    when Message
      topic_path(subject.topic, anchor: message_dom_id(subject))
    when WikiEdit
      wiki_edit_target_path(subject)
    else
      activities_path
    end
  end

  private

  def wiki_edit_target_path(edit)
    case edit.domain
    when "tree" then edit.feature_group ? feature_group_path(edit.feature_group.slug) : activities_path
    when "classification" then topic_path(edit.topic)
    else bug_triage_path(edit.topic)
    end
  end
end
