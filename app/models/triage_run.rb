class TriageRun < ApplicationRecord
  STATUSES = %w[claimed done failed timeout].freeze
  PHASES = %w[requeue first].freeze
  HELD = %w[security dry].freeze
  CLAIM_TTL = 1.hour
  TEXT_LIMITS = { error: 4000, failure_kind: 40, model: 100, effort: 100 }.freeze

  belongs_to :topic
  belongs_to :test_topic, class_name: "Topic", optional: true
  belongs_to :released_by, class_name: "User", optional: true
  has_many :files, class_name: "TriageFile", dependent: :destroy
  has_many :checks, class_name: "TriageCheck", dependent: :destroy
  has_many :commits, class_name: "TriageCommit", dependent: :destroy

  validates :status, inclusion: { in: STATUSES }
  validates :phase, inclusion: { in: PHASES }, allow_nil: true
  validates :held, inclusion: { in: HELD }, allow_nil: true

  scope :done, -> { where(status: "done") }
  scope :claimed, -> { where(status: "claimed") }
  scope :stale_claims, -> { claimed.where(claimed_at: ...CLAIM_TTL.ago) }
  scope :published, -> { done.where("triage_runs.held IS NULL OR triage_runs.released_at IS NOT NULL") }
  scope :without_result, -> { select(column_names - %w[result]) }

  # newest run of each topic, any status
  def self.latest_for(topic_ids)
    select("DISTINCT ON (triage_runs.topic_id) triage_runs.*")
      .where(topic_id: topic_ids)
      .order("triage_runs.topic_id, triage_runs.created_at DESC, triage_runs.id DESC")
  end

  def self.current(topic_id)
    done.where(topic_id: topic_id).order(created_at: :desc, id: :desc).first
  end

  def self.public_current(topic_id)
    published.where(topic_id: topic_id).order(created_at: :desc, id: :desc).first
  end

  def published?
    status == "done" && (held.nil? || released_at.present?)
  end

  def self.clean_text(value, limit)
    return nil if value.nil?

    String.new(value.to_s, encoding: Encoding::UTF_8).scrub.delete("\u0000")[0, limit]
  end

  def finish!(status:, **attrs)
    now = Time.current
    duration = attrs[:duration_s] || (started_at && now - started_at)
    assign_attributes(attrs.merge(status: status, finished_at: now, duration_s: duration))
    TEXT_LIMITS.each { |name, limit| self[name] = self.class.clean_text(self[name], limit) }
    save!
  end
end
