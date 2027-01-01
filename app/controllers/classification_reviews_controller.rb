class ClassificationReviewsController < ApplicationController
  include ClassificationFrameLoader

  before_action :require_authentication
  before_action :set_topic

  STALE = "Someone changed this classification since you loaded the page. Check the current version and try again.".freeze

  MERGED = "This thread was merged into another one since you loaded the page. Nothing was saved, this is the thread it is in now.".freeze

  def agree
    act("Agreed") { review.agree!(lock_version:) }
  end

  def update
    act("Saved") do
      new_feature = new_feature_params
      review.save!(lock_version: save_lock_version, attrs: classification_params, new_feature:,
                   node: (find_node unless new_feature))
    end
  end

  def take_llm
    act("LLM values taken") { review.take_llm!(lock_version:) }
  end

  def revert
    act("Reverted") do
      edit = WikiEdit.domain("classification").find_by(id: params[:edit_id].to_s[/\A\d+\z/])
      review.revert!(edit || raise(Classify::Review::Invalid, "No such change"), lock_version:)
    end
  end

  private

  def set_topic
    @topic = Topic.find(params[:topic_id])
    refuse_merged if @topic.merged?
  end

  # without the draft, it was made for the other thread
  def refuse_merged
    @topic = @topic.final_topic
    refuse(MERGED, draft: {})
  end

  def review
    Classify::Review.new(topic: @topic, user: current_user)
  end

  def lock_version
    params[:lock_version].to_s[/\A\d+\z/] || raise(Classify::Review::Stale)
  end

  def save_lock_version
    return lock_version unless params[:lock_version].to_s == "new"

    raise Classify::Review::Stale if ClassificationState.exists?(topic_id: @topic.id)
  end

  def classification_params
    raw = params[:classification]
    return {} unless raw.respond_to?(:permit)

    raw.permit(*ClassificationState::FIELDS).to_h
  end

  def find_node
    key = params[:node].to_s[/\A\d+\z/]
    return nil unless key

    FeatureGroup.live.find_by(id: key) || raise(Classify::Review::Invalid, "No such feature")
  end

  def new_feature_params
    name = params[:new_feature_name].to_s.strip
    return nil if name.blank?

    { name:, area: FeatureGroup.live.find_by(id: params[:new_feature_area].to_s[/\A\d+\z/]) }
  end

  def back_path
    params[:from] == "triage" ? topic_triage_path(@topic) : topic_classification_path(@topic)
  end

  def act(notice)
    Wiki::Limits.check!(current_user)
    yield
    redirect_to back_path, notice: notice
  rescue Classify::Review::Stale, ActiveRecord::StaleObjectError
    @topic.reload.merged? ? refuse_merged : refuse(STALE)
  rescue Classify::Review::Invalid, Wiki::Limits::Reached => e
    refuse(e.message)
  end

  def refuse(message, draft: self.draft)
    return redirect_to(back_path, alert: message) unless turbo_frame_request? && params[:from] != "triage"

    load_classification_frame
    flash.now[:alert] = message
    @draft = draft
    render "topic_classifications/show", status: :unprocessable_entity
  end

  def draft
    return {} unless action_name == "update"

    classification_params.merge(params.permit(:node, :node_name, :new_feature_name, :new_feature_area, :new_feature_area_name).to_h)
  end
end
