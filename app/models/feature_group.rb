class FeatureGroup < ApplicationRecord
  SOURCES = %w[seed llm human].freeze
  # /features/new is the form
  RESERVED_SLUGS = %w[new].freeze

  belongs_to :merged_into, class_name: "FeatureGroup", optional: true
  belongs_to :parent, class_name: "FeatureGroup", optional: true
  has_many :children, class_name: "FeatureGroup", foreign_key: :parent_id, inverse_of: :parent
  has_many :feature_group_topics
  has_many :topics, through: :feature_group_topics
  has_many :feature_group_versions, dependent: :delete_all

  before_destroy :delete_tree_history, prepend: true

  validates :name, presence: true
  validates :slug, presence: true
  validates :slug, exclusion: { in: RESERVED_SLUGS }, if: :will_save_change_to_slug?
  validates :source, inclusion: { in: SOURCES }

  validate :tree_rules

  before_validation :assign_slug, on: :create

  scope :live, -> { where(merged_into_id: nil) }
  scope :areas, -> { live.where(area: true).order(:name) }
  scope :categories, -> { live.where(category: true).order(:name) }

  def self.area_id_sql(table_alias)
    "CASE WHEN #{table_alias}.area THEN #{table_alias}.id ELSE #{table_alias}.parent_id END"
  end

  def self.category_id_sql(table_alias)
    "CASE WHEN #{table_alias}.category THEN #{table_alias}.id WHEN #{table_alias}.area THEN #{table_alias}.parent_id END"
  end

  def self.normalize_name(str)
    str.to_s.strip.gsub(/\s+/, " ").downcase
  end

  # merged groups match too, so a merged-away name is not recreated
  def self.find_by_normalized_name(str)
    target = normalize_name(str)
    where("lower(regexp_replace(btrim(name), '\\s+', ' ', 'g')) = ?", target)
      .order(Arel.sql("merged_into_id IS NOT NULL"), :id).first&.surviving
  end

  def surviving
    group = self
    seen = Set.new
    while group.merged_into_id && seen.add?(group.id)
      group = group.merged_into
    end
    group
  end

  def area_node
    return if category?

    area? ? self : parent
  end

  def category_node
    return self if category?

    area? ? parent : parent&.parent
  end

  def display_name(sep = " \u203a ")
    parent && !area? ? "#{parent.name}#{sep}#{name}" : name
  end

  def subtree_ids
    if category?
      areas = children.live.pluck(:id)
      [ id ] + areas + FeatureGroup.live.where(parent_id: areas).pluck(:id)
    elsif area?
      [ id ] + children.live.pluck(:id)
    else
      [ id ]
    end
  end

  def merge_into!(other)
    other = other.surviving
    raise ArgumentError, "cannot merge into itself" if other.id == id
    raise ArgumentError, "a category can only merge into a category" if category? != other.category?
    raise ArgumentError, "an area can only merge into an area" if area? && !other.area?

    WebDatabaseBudget.authorized do
      transaction do
        moved = FeatureGroupTopic.where(feature_group_id: id).pluck(:topic_id)
        FeatureGroupTopic.where(feature_group_id: id).update_all(feature_group_id: other.id)
        FeatureGroup.where(merged_into_id: id).update_all(merged_into_id: other.id)
        FeatureGroup.where(parent_id: id).update_all(parent_id: other.id) if area? || category?
        update!(merged_into: other)
        moved.each do |topic_id|
          Wiki::Log.record!(domain: "classification", topic_id: topic_id, kind: "group_merge",
                            diff: { "feature_group_id" => [ id, other.id ] }, endorses: false)
        end
        Wiki::Log.record!(domain: "tree", feature_group_id: id, kind: "merge",
                          diff: { "merged_into_id" => [ nil, other.id ] }, endorses: false)
        Wiki::Log.record!(domain: "tree", feature_group_id: other.id, kind: "merge",
                          diff: { "merged_from_id" => id }, endorses: false)
      end
    end
  end

  private

  def delete_tree_history
    edits = WikiEdit.where(feature_group_id: id)
    Activity.where(subject_type: "WikiEdit", subject_id: edits.select(:id)).delete_all
    edits.delete_all
  end

  def tree_rules
    errors.add(:category, "cannot be an area") if category? && area?
    if category? && (new_record? || category_changed?) && feature_group_topics.exists?
      errors.add(:category, "cannot hold threads")
    end
    if category? && parent_id
      errors.add(:parent, "must be empty for a category")
    elsif area? && parent_id && !live_parent?(:category)
      errors.add(:parent, "must be a live category")
    elsif !area? && !category? && parent_id && !live_parent?(:area)
      errors.add(:parent, "must be a live area")
    end
    cleared = (:area if !area? && area_was) || (:category if !category? && category_was)
    errors.add(cleared, "cannot be cleared while it has children") if cleared && persisted? && children.live.exists?
  end

  def live_parent?(kind)
    parent&.public_send("#{kind}?") && parent.merged_into_id.nil?
  end

  def assign_slug
    return if slug.present? || name.blank?

    base = name.parameterize
    base = "group" if base.blank?
    candidate = base
    n = 1
    candidate = "#{base}-#{n += 1}" while RESERVED_SLUGS.include?(candidate) || FeatureGroup.exists?(slug: candidate)
    self.slug = candidate
  end
end
