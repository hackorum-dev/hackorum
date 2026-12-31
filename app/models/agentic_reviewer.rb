class AgenticReviewer < ApplicationRecord
  class NotAllowed < StandardError; end

  KEY_FORMAT = /\A[A-Za-z0-9_.-]{1,40}\z/

  belongs_to :user
  belongs_to :disabled_by, class_name: "User", optional: true
  has_many :agentic_reviews, dependent: :destroy
  has_many :api_tokens, dependent: :destroy

  validates :name, presence: true, length: { maximum: 40 }, format: { without: /[[:cntrl:]]/ }
  validates :name, uniqueness: { case_sensitive: false }
  validate :category_colors_valid
  validate :homepage_url_valid

  scope :active, -> { where(disabled_at: nil).joins(:user).merge(User.active) }

  def owner_name
    return "Unknown" unless user
    return "Deleted user" if user.deleted_at

    user.person&.safe_public_name || user.username.presence || "User ##{user_id}"
  end

  def color_for(category)
    category_colors[category.to_s]
  end

  def categories_in_use
    from_counts = agentic_reviews.pluck(:counts).flat_map { |rows| Array(rows).map { |r| r["category"] } }
    from_findings = AgenticReviewFinding.where(agentic_review_id: agentic_reviews.select(:id)).distinct.pluck(:category)
    Set.new(from_counts + from_findings)
  end

  def update_category_colors(map)
    map = map.to_h.transform_keys(&:to_s)
    self.category_colors = map
    return false unless valid?

    removed = categories_in_use.reject { |c| map.key?(c) }
    if removed.any?
      removed.each { |c| errors.add(:category_colors, "#{c} is used by stored reviews, change its color instead") }
      restore_attributes([ :category_colors ])
      return false
    end

    transaction do
      save!
      WebDatabaseBudget.authorized { recolor_reviews! }
    end
    true
  end

  def disable!(by:)
    raise NotAllowed, "not allowed" if disabled_at && !by.admin? && disabled_by_id != by.id
    update!(disabled_at: Time.current, disabled_by: by)
  end

  def enable!(by:)
    raise NotAllowed, "not allowed" unless by.admin? || (by.id == user_id && disabled_by_id == user_id)
    update!(disabled_at: nil, disabled_by: nil)
  end

  private

  def recolor_reviews!
    agentic_reviews.find_each do |review|
      review.counts = Array(review.counts).map do |row|
        row.merge("color" => category_colors.fetch(row["category"], row["color"]))
      end
      review.findings.each do |finding|
        new_color = category_colors[finding.category]
        finding.update_columns(color: new_color) if new_color && new_color != finding.color
      end
      review.color = review.compute_color
      review.save!
    end
  end

  def homepage_url_valid
    return if homepage_url.blank?

    uri = begin
      URI.parse(homepage_url)
    rescue URI::InvalidURIError
      nil
    end
    ok = homepage_url.length <= 2000 && uri.is_a?(URI::HTTP) && uri.host.present?
    errors.add(:homepage_url, "must be an http or https URL of at most 2000 characters") unless ok
  end

  def category_colors_valid
    unless category_colors.is_a?(Hash)
      errors.add(:category_colors, "must be a map")
      return
    end
    category_colors.each do |key, color|
      errors.add(:category_colors, "key #{key.to_s.inspect} is invalid") unless key.to_s.match?(KEY_FORMAT)
      errors.add(:category_colors, "color for #{key} must be one of #{AgenticReviews::Colors::CATEGORY.join(', ')}") unless AgenticReviews::Colors::CATEGORY.include?(color)
    end
  end
end
