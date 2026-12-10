class AgenticReview < ApplicationRecord
  belongs_to :agentic_reviewer
  belongs_to :message
  belongs_to :hidden_by, class_name: "User", optional: true
  has_many :findings, -> { order(:position) }, class_name: "AgenticReviewFinding", dependent: :delete_all

  scope :visible, -> { where(hidden_at: nil).joins(:agentic_reviewer).merge(AgenticReviewer.active) }

  def compute_color
    colors = [ verdict_color ] + Array(counts).select { |r| r["count"].to_i > 0 }.map { |r| r["color"] }
    AgenticReviews::Colors.worst(colors) || "green"
  end
end
