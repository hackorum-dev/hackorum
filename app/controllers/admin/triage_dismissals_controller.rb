# frozen_string_literal: true

class Admin::TriageDismissalsController < Admin::BaseController
  def dismiss_link
    topic = Topic.find(params[:topic_id]).final_topic
    other = Topic.find(params[:other_topic_id]).final_topic
    if topic == other
      redirect_to topic_triage_path(topic), alert: "A thread cannot be unlinked from itself"
    else
      Bugs::Review.new(topic: topic, user: current_user).remove_link!(other, lock_version: nil)
      redirect_to topic_triage_path(topic), notice: "Same-bug link removed"
    end
  rescue Bugs::Review::Invalid, Bugs::Review::Stale
    redirect_to topic_triage_path(topic), alert: "The link was already removed"
  end

  def remove_commit_link
    topic = Topic.find(params[:topic_id]).final_topic
    commit = Commit.find(params[:commit_id])
    if Triage::Dismissals.remove_commit_link!(topic, commit, by: current_user)
      redirect_to topic_triage_path(topic), notice: "Commit link removed"
    else
      redirect_to topic_triage_path(topic), alert: "No triage link to this commit"
    end
  end
end
