module AgenticReviews
  class Submit
    class Error < StandardError; end
    class Invalid < Error; end
    class UnknownCategory < Error; end
    class NotAPatchset < Error; end
    class MessageNotFound < Error; end
    class HiddenByAdmin < Error; end
    class ReviewerDisabled < Error; end

    Result = Data.define(:review, :created)

    TOP_KEYS = %w[rfc_message_id url verdict verdict_color reviewed_at counts findings].freeze
    FINDING_KEYS = %w[id category text url status].freeze
    KEY_FORMAT = /\A[A-Za-z0-9_.-]+\z/
    MAX_RFC_MESSAGE_ID = 998
    MAX_VERDICT = 40
    MAX_TEXT = 500
    MAX_URL = 2000
    MAX_FINDINGS = 300
    CLOCK_SKEW = 5.minutes

    def self.call(reviewer:, payload:)
      new(reviewer, payload).call
    end

    def self.delete(reviewer:, rfc_message_id:)
      ensure_enabled!(reviewer)
      message = find_message(rfc_message_id)
      return false unless message

      AgenticReview.transaction do
        review = AgenticReview.lock.find_by(agentic_reviewer_id: reviewer.id, message_id: message.id)
        next false unless review
        raise HiddenByAdmin, "this review was hidden by an admin" if review.hidden_at

        review.destroy!
        true
      end
    end

    def self.ensure_enabled!(reviewer)
      raise ReviewerDisabled, "reviewer is disabled" if reviewer.disabled_at
      raise ReviewerDisabled, "reviewer owner may not use agentic reviews" unless reviewer.user.has_feature?(:agentic_reviews)
    end

    def self.find_message(rfc_message_id)
      raw = rfc_message_id.to_s.strip
      return nil if raw.empty?

      bare = raw.delete_prefix("<").delete_suffix(">")
      Message.where(message_id: [ raw, bare, "<#{bare}>" ].uniq).order(:id).first
    end

    def initialize(reviewer, payload)
      @reviewer = reviewer
      @payload = payload
    end

    def call
      raise Invalid, "body must be a JSON object" unless @payload.is_a?(Hash)

      self.class.ensure_enabled!(@reviewer)

      attrs = validate
      message = self.class.find_message(@payload["rfc_message_id"])
      raise MessageNotFound, "message not found" unless message
      raise NotAPatchset, "message is not a patch submission" unless message.is_patch_submission

      resolve_colors(attrs)
      persist(message, attrs)
    rescue ActiveRecord::RecordNotUnique
      @retried ? raise : (@retried = true; retry)
    end

    private

    def persist(message, attrs)
      # a savepoint, so the retry on RecordNotUnique works inside a caller's transaction
      AgenticReview.transaction(requires_new: true) do
        review = AgenticReview.lock.find_by(agentic_reviewer_id: @reviewer.id, message_id: message.id)
        raise HiddenByAdmin, "this review was hidden by an admin" if review&.hidden_at

        now = Time.current
        created = review.nil?
        review ||= AgenticReview.new(agentic_reviewer: @reviewer, message: message, submitted_at: now)
        review.edited_at = now unless created
        review.assign_attributes(
          url: attrs[:url], verdict: attrs[:verdict], verdict_color: attrs[:verdict_color],
          counts: attrs[:counts], reviewed_at: attrs[:reviewed_at] || now
        )
        review.color = review.compute_color
        review.save!

        review.findings.delete_all unless created
        rows = attrs[:findings].each_with_index.map do |f, i|
          f.merge(agentic_review_id: review.id, position: i)
        end
        AgenticReviewFinding.insert_all!(rows) if rows.any?
        review.findings.reset

        Result.new(review: review, created: created)
      end
    end

    def validate
      unknown = @payload.keys - TOP_KEYS
      invalid("unknown field(s): #{unknown.sort.join(', ')}") if unknown.any?

      line!(@payload["rfc_message_id"], "rfc_message_id", MAX_RFC_MESSAGE_ID, required: true)
      {
        url: url!(@payload["url"], "url", required: true),
        verdict: line!(@payload["verdict"], "verdict", MAX_VERDICT),
        verdict_color: verdict_color!,
        reviewed_at: reviewed_at!,
        counts: counts!,
        findings: findings!
      }
    end

    def invalid(msg)
      raise Invalid, msg
    end

    def line!(value, name, max, required: false)
      if value.nil?
        invalid("#{name} is required") if required
        return nil
      end
      invalid("#{name} must be a string") unless value.is_a?(String)
      invalid("#{name} must not be empty") if value.strip.empty?
      invalid("#{name} must be at most #{max} characters") if value.length > max
      invalid("#{name} must be a single line") if value.match?(/[[:cntrl:]]/)
      value
    end

    def url!(value, name, required: false)
      return (required ? invalid("#{name} is required") : nil) if value.nil?

      invalid("#{name} must be a string") unless value.is_a?(String)
      invalid("#{name} must be at most #{MAX_URL} characters") if value.length > MAX_URL
      uri = begin
        URI.parse(value)
      rescue URI::InvalidURIError
        invalid("#{name} is not a valid URL")
      end
      invalid("#{name} must be an http or https URL") unless uri.is_a?(URI::HTTP) && uri.host.present?
      value
    end

    def verdict_color!
      value = @payload["verdict_color"]
      return nil if value.nil?

      invalid("verdict_color must be one of #{Colors::ALL.join(', ')}") unless Colors::ALL.include?(value)
      value
    end

    def reviewed_at!
      value = @payload["reviewed_at"]
      return nil if value.nil?

      invalid("reviewed_at must be an ISO 8601 timestamp") unless value.is_a?(String)
      time = begin
        Time.iso8601(value)
      rescue ArgumentError
        invalid("reviewed_at must be an ISO 8601 timestamp")
      end
      invalid("reviewed_at must not be in the future") if time > Time.current + CLOCK_SKEW
      time
    end

    def key!(value, name)
      invalid("#{name} must be a string") unless value.is_a?(String)
      invalid("#{name} must match [A-Za-z0-9_.-] and be 1-40 characters") unless value.length <= 40 && value.match?(KEY_FORMAT)
      value
    end

    def counts!
      counts = @payload["counts"]
      invalid("counts must be an object of category to count") unless counts.is_a?(Hash)

      counts.map do |category, n|
        key!(category, "count category")
        invalid("count for #{category} must be a non-negative integer") unless n.is_a?(Integer) && n >= 0
        { "category" => category, "count" => n }
      end
    end

    def findings!
      list = @payload["findings"]
      return [] if list.nil?

      invalid("findings must be an array") unless list.is_a?(Array)
      invalid("findings must have at most #{MAX_FINDINGS} items") if list.size > MAX_FINDINGS

      seen = Set.new
      list.each_with_index.map do |f, i|
        invalid("finding #{i} must be an object") unless f.is_a?(Hash)
        unknown = f.keys - FINDING_KEYS
        invalid("finding #{i} has unknown field(s): #{unknown.sort.join(', ')}") if unknown.any?

        fid = f["id"]
        if fid
          key!(fid, "finding #{i} id")
          invalid("finding #{i} id is not 1-32 characters") if fid.length > 32
          invalid("duplicate finding id #{fid}") unless seen.add?(fid)
        end
        status = f["status"] || "open"
        invalid("finding #{i} status must be one of #{AgenticReviewFinding::STATUSES.join(', ')}") unless AgenticReviewFinding::STATUSES.include?(status)

        {
          fid: fid,
          category: key!(f["category"], "finding #{i} category"),
          text: line!(f["text"], "finding #{i} text", MAX_TEXT, required: true),
          url: url!(f["url"], "finding #{i} url"),
          status: status
        }
      end
    end

    def resolve_colors(attrs)
      map = @reviewer.category_colors
      used = attrs[:counts].map { |r| r["category"] } + attrs[:findings].map { |f| f[:category] }
      unknown = used.uniq.reject { |c| map.key?(c) }
      raise UnknownCategory, "unknown categories: #{unknown.sort.join(', ')}" if unknown.any?

      attrs[:counts].each { |r| r["color"] = map[r["category"]] }
      attrs[:findings].each { |f| f[:color] = map[f[:category]] }
    end
  end
end
