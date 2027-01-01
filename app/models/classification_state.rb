class ClassificationState < ApplicationRecord
  FIELDS = %w[kind size enhancement not_a_bug].freeze

  belongs_to :topic
  belongs_to :classification_run, optional: true

  validates :kind, inclusion: { in: Classify::KIND_TAGS }
  validates :size, inclusion: { in: Classify::SIZE_TAGS }, if: :sized?
  validates :size, absence: true, unless: :sized?
  validates :enhancement, inclusion: { in: [ true, false ] }, if: :sized?
  validates :enhancement, absence: true, unless: :sized?
  validate :not_a_bug_only_for_bug

  scope :bug_threads, -> { where(kind: "bug", not_a_bug: false) }
  scope :llm_bug_threads, -> {
    bug_threads.where(classification_run_id: ClassificationRun.done.where(kind: "bug").where("not_a_bug IS NOT TRUE").select(:id))
  }
  scope :feature_threads, -> { where(kind: Classify::SIZED_KINDS) }
  scope :human, -> { where(human: true) }
  scope :hiding_bugs, -> { human.where.not(kind: "bug") }

  def sized?
    Classify::SIZED_KINDS.include?(kind)
  end

  def tags
    list = [ kind, size ]
    list << Classify::ENHANCEMENT_TAG if enhancement
    list << "not-a-bug" if not_a_bug && kind == "bug"
    list.compact
  end

  private

  def not_a_bug_only_for_bug
    errors.add(:not_a_bug, "only applies to bug threads") if not_a_bug && kind != "bug"
  end
end
