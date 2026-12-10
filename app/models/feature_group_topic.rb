class FeatureGroupTopic < ApplicationRecord
  belongs_to :feature_group, optional: true
  belongs_to :topic

  validates :source, inclusion: { in: FeatureGroup::SOURCES }
  validate :not_a_category

  scope :with_area, -> {
    joins(:feature_group).where("feature_groups.area OR feature_groups.parent_id IS NOT NULL")
  }

  def human?
    source == "human"
  end

  private

  def not_a_category
    errors.add(:feature_group, "cannot be a category") if feature_group&.category?
  end
end
