class BugEdit < ApplicationRecord
  KINDS = %w[agree edit group link_add link_remove link_relation suggestion_dismiss
             llm_rerun llm_link group_merge group_release group_auto].freeze
  HUMAN_KINDS = %w[agree edit group link_add link_remove link_relation suggestion_dismiss].freeze
  NOTIFY_KINDS = %w[edit group link_add link_remove link_relation llm_rerun].freeze
  REVERTIBLE = %w[edit group link_add link_remove link_relation suggestion_dismiss].freeze

  belongs_to :topic
  belongs_to :user, optional: true

  validates :kind, inclusion: { in: KINDS }

  scope :human, -> { where(kind: HUMAN_KINDS) }
  scope :endorsing_since, ->(time) {
    rows = human.where(endorses: true).where.not(user_id: nil)
    time ? rows.where("bug_edits.created_at >= ?", time) : rows
  }
end
