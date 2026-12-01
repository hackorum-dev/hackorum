class TriageCommit < ApplicationRecord
  ROLES = %w[fix introduced].freeze
  FOUND_BY = %w[agent bisect].freeze

  belongs_to :triage_run
  belongs_to :topic
  belongs_to :commit, optional: true

  validates :role, inclusion: { in: ROLES }
  validates :found_by, inclusion: { in: FOUND_BY }
end
