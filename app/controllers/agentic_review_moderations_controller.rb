class AgenticReviewModerationsController < ApplicationController
  before_action :require_admin

  def hide
    review = AgenticReview.find(params[:id])
    review.update!(hidden_at: Time.current, hidden_by: current_user)
    redirect_to topic_path(review.message.topic)
  end

  def unhide
    review = AgenticReview.find(params[:id])
    review.update!(hidden_at: nil, hidden_by: nil)
    redirect_to topic_path(review.message.topic)
  end

  def disable
    AgenticReviewer.find(params[:id]).disable!(by: current_user)
    redirect_back fallback_location: root_path
  end

  def enable
    AgenticReviewer.find(params[:id]).enable!(by: current_user)
    redirect_back fallback_location: root_path
  end

  private

  def require_admin
    return head :not_found unless current_admin?

    allow_model_writes
  end
end
