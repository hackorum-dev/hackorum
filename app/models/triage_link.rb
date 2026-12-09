class TriageLink < ApplicationRecord
  EVIDENCE = %w[human same_fix same_test same_signature judged].freeze
  SOURCES = %w[agent server human].freeze
  RELATIONS = %w[same_bug fix_together].freeze

  attr_accessor :mechanical

  belongs_to :topic
  belongs_to :other_topic, class_name: "Topic"
  belongs_to :triage_run, optional: true

  validates :evidence, inclusion: { in: EVIDENCE }
  validates :source, inclusion: { in: SOURCES }
  validates :relation, inclusion: { in: RELATIONS }
  validate :ordered_pair

  scope :for_topic, ->(topic_id) { where(topic_id: topic_id).or(where(other_topic_id: topic_id)) }

  def self.pair(a, b)
    [ a, b ].sort
  end

  def self.upsert_pair!(a, b, evidence:, source:, run: nil, details: {})
    raise ArgumentError, "cannot link a topic with itself" if a == b
    raise ArgumentError, "unknown evidence #{evidence.inspect}" unless EVIDENCE.include?(evidence)

    low, high = pair(a, b)
    return nil if TriageDismissal.link_dismissed?(low, high)

    attempts = 0
    begin
      transaction(requires_new: true) do
        link = find_or_initialize_by(topic_id: low, other_topic_id: high)
        stronger = link.new_record? || EVIDENCE.index(evidence) < EVIDENCE.index(link.evidence)
        if stronger
          link.assign_attributes(evidence: evidence, source: source, triage_run_id: run&.id, details: details)
          link.save!
        end
        link
      end
    rescue ActiveRecord::RecordNotUnique
      attempts += 1
      retry if attempts < 2
      raise
    end
  end

  def self.unlink!(a, b)
    low, high = pair(a, b)
    where(topic_id: low, other_topic_id: high).delete_all.positive?
  end

  def other(topic_id)
    topic_id == self.topic_id ? other_topic_id : self.topic_id
  end

  private

  def ordered_pair
    return if topic_id.nil? || other_topic_id.nil?
    errors.add(:other_topic_id, "must be greater than topic_id") unless topic_id < other_topic_id
  end
end
