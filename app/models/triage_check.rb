class TriageCheck < ApplicationRecord
  OUTCOMES = %w[fail pass skip n/a broken].freeze

  belongs_to :triage_run
  belongs_to :topic

  validates :outcome, inclusion: { in: OUTCOMES }
end
