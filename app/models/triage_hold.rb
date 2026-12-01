class TriageHold < ApplicationRecord
  DECISIONS = %w[released cleared].freeze

  belongs_to :topic
  belongs_to :triage_run, optional: true
  belongs_to :decided_by, class_name: "User", optional: true

  validates :decision, inclusion: { in: DECISIONS }, allow_nil: true

  scope :active, -> { where(decided_at: nil) }
end
