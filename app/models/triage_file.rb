class TriageFile < ApplicationRecord
  KINDS = %w[manifest test_patch debug_patch matrix proof builds log].freeze

  belongs_to :triage_run

  validates :kind, inclusion: { in: KINDS }
end
