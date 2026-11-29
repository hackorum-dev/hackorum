class CommitPerson < ApplicationRecord
  COMMITTER = "committer".freeze
  ROLES = %w[committer author reviewer reported_by tested_by co_author diagnosed_by suggested_by].freeze
  # Display order for the sidebar credits section.
  DISPLAY_ORDER = %w[author reviewer tested_by reported_by diagnosed_by suggested_by co_author committer].freeze
  SOURCES = %w[parsed llm committer].freeze

  belongs_to :commit
  belongs_to :person, optional: true
  belongs_to :topic, optional: true

  validates :role, inclusion: { in: ROLES }
  validates :source, inclusion: { in: SOURCES }

  scope :parsed, -> { where(source: "parsed") }
  scope :llm, -> { where(source: "llm") }
  scope :committer_sourced, -> { where(source: "committer") }
  # LLM-suggested reviewers are too noisy to show as credits
  scope :shown, -> { where.not(source: "llm", role: "reviewer") }
end
