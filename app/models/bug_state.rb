class BugState < ApplicationRecord
  VERDICTS = %w[confirmed_bug already_fixed likely_not_a_bug needs_info multi_report].freeze
  IMPACTS = %w[high medium low].freeze
  EFFECTS = %w[crash corruption wrong_results error cosmetic].freeze
  REVIEW_STATES = %w[unreviewed once reviewed stale].freeze

  belongs_to :topic
  belongs_to :triage_run, optional: true
  has_one :thread_facts, class_name: "BugThread", primary_key: :topic_id, foreign_key: :topic_id

  validates :verdict, inclusion: { in: VERDICTS }
  validates :impact, inclusion: { in: IMPACTS }, allow_nil: true
  validates :effect, inclusion: { in: EFFECTS }, allow_nil: true

  scope :review_state, ->(name) {
    case name.to_s
    when "unreviewed" then where(human: false)
    when "once" then where(human: true, endorsement_count: 1)
    when "reviewed" then where(endorsement_count: 2..)
    when "stale" then where(human: true, endorsement_count: 0)
    else none
    end
  }

  scope :llm_not_a_bug, -> {
    where(<<~SQL.squish)
      EXISTS (SELECT 1 FROM triage_runs tr
              WHERE tr.id = bug_states.triage_run_id AND tr.verdict = 'likely_not_a_bug')
      OR COALESCE((SELECT cr.not_a_bug FROM classification_runs cr
                   WHERE cr.topic_id = bug_states.topic_id AND cr.status = 'done'
                   ORDER BY cr.created_at DESC, cr.id DESC LIMIT 1), FALSE)
    SQL
  }

  scope :listed, -> { where.not(topic_id: ClassificationState.hiding_bugs.select(:topic_id)) }

  scope :human_not_a_bug, -> { where(human: true, verdict: "likely_not_a_bug") }

  def review_state
    if !human then "unreviewed"
    elsif endorsement_count >= 2 then "reviewed"
    elsif endorsement_count == 1 then "once"
    else "stale"
    end
  end
end
