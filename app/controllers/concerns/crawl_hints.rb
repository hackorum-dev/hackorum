module CrawlHints
  extend ActiveSupport::Concern

  PAGING_PARAMS = %w[page cursor viewing_since].freeze

  included do
    class_attribute :crawl_hints_nofollow, default: false
    class_attribute :crawl_hints_only, default: nil
    after_action :set_robots_tag
  end

  class_methods do
    def crawl_hints(nofollow: true, only: nil)
      self.crawl_hints_nofollow = nofollow
      self.crawl_hints_only = only && Array(only).map(&:to_s)
    end
  end

  private

  def set_robots_tag
    return unless request.get? && response.media_type == "text/html"

    if (request.query_parameters.keys - PAGING_PARAMS).any?
      response.set_header("X-Robots-Tag", "noindex, nofollow")
    elsif crawl_hints_nofollow && (crawl_hints_only.nil? || crawl_hints_only.include?(action_name))
      response.set_header("X-Robots-Tag", "nofollow")
    end
  end
end
