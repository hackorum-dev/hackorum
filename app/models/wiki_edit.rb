class WikiEdit < ApplicationRecord
  DOMAINS = %w[bug classification tree].freeze
  BUG_STATE_DOMAINS = %w[bug classification].freeze
  GROUP_KINDS = %w[group group_merge group_release group_auto].freeze

  KINDS = {
    "bug" => %w[agree edit link_add link_remove link_relation suggestion_dismiss llm_rerun llm_link],
    "classification" => %w[agree edit group llm_rerun tree_apply group_merge group_release group_auto],
    "tree" => %w[create rename summary move agree merge tree_apply]
  }.freeze
  HUMAN_KINDS = {
    "bug" => %w[agree edit link_add link_remove link_relation suggestion_dismiss],
    "classification" => %w[agree edit group],
    "tree" => %w[create rename summary move agree]
  }.freeze
  NOTIFY_KINDS = {
    "bug" => %w[edit link_add link_remove link_relation llm_rerun],
    "classification" => %w[edit group llm_rerun],
    "tree" => %w[rename summary move]
  }.freeze
  REVERTIBLE = {
    "bug" => %w[edit link_add link_remove link_relation suggestion_dismiss],
    "classification" => %w[edit group],
    "tree" => %w[rename summary move]
  }.freeze

  belongs_to :topic, optional: true
  belongs_to :feature_group, optional: true
  belongs_to :user, optional: true

  validates :domain, inclusion: { in: DOMAINS }
  validates :kind, inclusion: { in: ->(edit) { KINDS.fetch(edit.domain, []) } }
  validate :exactly_one_target

  scope :domain, ->(domain) { where(domain: domain) }
  scope :endorsing_since, ->(time) {
    human = HUMAN_KINDS.map { |domain, kinds| arel_table[:domain].eq(domain).and(arel_table[:kind].in(kinds)) }.reduce(:or)
    rows = where(human).where(endorses: true).where.not(user_id: nil)
    time ? rows.where(arel_table[:created_at].gteq(time)) : rows
  }

  def human?
    HUMAN_KINDS.fetch(domain, []).include?(kind)
  end

  def revertible?
    REVERTIBLE.fetch(domain, []).include?(kind)
  end

  private

  def exactly_one_target
    errors.add(:base, "needs exactly one of topic or feature group") if topic_id.present? == feature_group_id.present?
  end
end
