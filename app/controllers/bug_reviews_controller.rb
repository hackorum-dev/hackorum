class BugReviewsController < ApplicationController
  include TriageFrameLoader

  before_action :require_authentication
  before_action :set_topic

  STALE = "Someone changed this bug since you loaded the page. Check the current version and try again.".freeze

  MERGED = "This thread was merged into another one since you loaded the page. Nothing was saved, this is the thread it is in now.".freeze

  def agree
    act("Agreed") { review.agree!(lock_version:) }
  end

  def update
    act("Saved", refused: method(:keep_draft)) do
      BugState.transaction do
        group_changed = group_changed?
        edit = review.edit!(lock_version:, attrs: bug_params, agree_unchanged: !group_changed)
        review.set_group!(find_group, lock_version: nil, endorse: edit.nil?) if group_changed
      end
    end
  end

  def take_llm
    act("LLM values taken") { review.take_llm!(lock_version:) }
  end

  def group
    act("Group changed") { review.set_group!(find_group, lock_version:) }
  end

  def link
    act("Linked") { review.add_link!(other_topic, lock_version:, relation: params[:relation].presence&.to_s || "same_bug") }
  end

  def relink
    act("Link changed") { review.set_link_relation!(other_topic, params[:relation].to_s, lock_version:) }
  end

  def dismiss
    act("Suggestion dismissed") { review.dismiss_suggestion!(other_topic, lock_version:) }
  end

  def unlink
    act("Unlinked") { review.remove_link!(other_topic, lock_version:) }
  end

  def revert
    act("Reverted") do
      edit = Bugs::Visibility.new(current_user).edits.find_by(id: params[:edit_id].to_s[/\A\d+\z/])
      review.revert!(edit || raise(Bugs::Review::Invalid, "No such change"), lock_version:)
    end
  end

  private

  def set_topic
    @topic = Topic.find(params[:topic_id])
    return refuse_merged if @topic.merged?

    render_404 unless visible?
  end

  def refuse_merged
    @topic = @topic.final_topic
    visible? ? refuse(MERGED) : render_404
  end

  def visible? = Bugs::Visibility.new(current_user).topic_visible?(@topic.id)

  def review
    Bugs::Review.new(topic: @topic, user: current_user)
  end

  def lock_version
    params[:lock_version].to_s[/\A\d+\z/] || raise(Bugs::Review::Stale)
  end

  def bug_params
    raw = params[:bug]
    return {} unless raw.respond_to?(:permit)

    raw.permit(:verdict, :impact, :effect, :summary, :impact_note, affected_versions: []).to_h
  end

  def group_changed?
    return false unless params.key?(:feature_group) || params.key?(:feature_group_name)

    FeatureGroupTopic.find_by(topic_id: @topic.id)&.feature_group&.surviving&.id != find_group&.surviving&.id
  end

  def find_group
    key = params[:feature_group].to_s.strip
    return find_group_by_name if key.blank?

    FeatureGroup.find_by(slug: key) || FeatureGroup.find_by(id: key[/\A\d+\z/]) || raise(Bugs::Review::Invalid, "No such group")
  end

  def find_group_by_name
    name = params[:feature_group_name].to_s.strip
    return nil if name.blank?

    FeatureGroup.live.where("lower(name) = ?", name.downcase).order(:id).first || raise(Bugs::Review::Invalid, "Unknown feature group")
  end

  def other_topic
    id = Bugs::TopicRef.id(params[:other_topic_id].presence || params[:other_topic_query])
    topic = id && Topic.find_by(id:)
    raise Bugs::Review::Invalid, "No such thread" unless topic

    topic.final_topic
  end

  def act(notice, refused: method(:refuse))
    Wiki::Limits.check!(current_user)
    yield
    redirect_to topic_triage_path(@topic), notice: notice
  rescue Bugs::Review::Stale, ActiveRecord::StaleObjectError
    @topic.reload.merged? ? refuse_merged : refused.call(STALE)
  rescue Bugs::Review::Invalid, Wiki::Limits::Reached => e
    refused.call(e.message)
  end

  def refuse(message)
    redirect_to topic_triage_path(@topic), alert: message
  end

  def keep_draft(message)
    return refuse(message) unless turbo_frame_request? && load_triage_frame

    flash.now[:alert] = message
    @bug_draft = bug_draft
    render "topic_triages/show", status: :unprocessable_entity
  end

  def bug_draft
    draft = bug_params
    draft["affected_versions"] = Array(draft["affected_versions"])
    %w[feature_group feature_group_name].each { |k| draft[k] = params[k].to_s if params.key?(k) }
    draft
  end
end
