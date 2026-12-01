class TriageRequest < ApplicationRecord
  belongs_to :topic
  belongs_to :triage_run, optional: true
  belongs_to :requested_by, class_name: "User", optional: true

  scope :open, -> { where(triage_run_id: nil) }
end
