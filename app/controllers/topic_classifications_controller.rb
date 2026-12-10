class TopicClassificationsController < ApplicationController
  include ClassificationFrameLoader

  FRAME = "topic-classification-modal".freeze

  before_action :set_topic

  def show
    return redirect_to_topic(@topic) unless turbo_frame_request?

    load_classification_frame
  end

  private

  def set_topic
    @topic = Topic.find(params[:topic_id])
    return unless @topic.merged?

    target = @topic.final_topic
    return redirect_to_topic(target) unless turbo_frame_request?

    redirect_to topic_classification_path(target), status: :moved_permanently
  end

  def redirect_to_topic(topic)
    flash.keep
    redirect_to topic_path(topic, classification: "open")
  end
end
