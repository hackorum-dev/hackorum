class TriageDismissal < ApplicationRecord
  belongs_to :topic
  belongs_to :other_topic, class_name: "Topic", optional: true
  belongs_to :commit, optional: true
  belongs_to :dismissed_by, class_name: "User", optional: true

  validate :one_target

  def self.link_dismissed?(a, b)
    low, high = TriageLink.pair(a, b)
    exists?(topic_id: low, other_topic_id: high)
  end

  def self.commit_dismissed?(topic_id, commit_id)
    exists?(topic_id: topic_id, commit_id: commit_id)
  end

  private

  def one_target
    errors.add(:base, "needs exactly one target") if other_topic_id.nil? == commit_id.nil?
  end
end
