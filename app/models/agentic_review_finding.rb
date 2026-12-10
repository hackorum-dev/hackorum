class AgenticReviewFinding < ApplicationRecord
  STATUSES = %w[open fixed withdrawn].freeze

  belongs_to :agentic_review
end
