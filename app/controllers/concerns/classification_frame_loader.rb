module ClassificationFrameLoader
  extend ActiveSupport::Concern

  private

  def load_classification_frame
    @state = ClassificationState.find_by(topic_id: @topic.id)
    @node = FeatureGroupTopic.find_by(topic_id: @topic.id)&.feature_group&.surviving
    @edits = WikiEdit.domain("classification").where(topic_id: @topic.id).includes(:user).order(id: :desc).to_a
    return unless @state

    @endorsers = helpers.classification_endorsers(@state)
    @llm_run = @state.classification_run if @state.llm_differs
  end
end
