module AgenticReviews
  # Summary of a topic's agentic reviews: the latest patchset if reviewed, else the
  # most recent reviewed one. Reviews reach topics only through messages.topic_id.
  module TopicSummaries
    TopicSummary = Data.define(:mode, :color, :badge, :message_id, :version, :latest_version, :latest_message_id, :created_at, :lines)
    Line = Data.define(:reviewer_name, :owner_name, :verdict, :verdict_color, :color, :counts, :url)

    REVIEWER_PRELOAD = { agentic_reviewer: { user: { person: :default_alias } } }.freeze

    def self.load(topic_ids)
      patchsets = Patchsets.versions(topic_ids)
      return {} if patchsets.empty?

      reviews = AgenticReview.visible
                             .joins(:message)
                             .where(messages: { topic_id: patchsets.keys, is_patch_submission: true })
                             .eager_load(REVIEWER_PRELOAD)
                             .to_a
      Person.preload_safe_public_names(reviews.filter_map { |r| r.agentic_reviewer&.user&.person })
      by_message = reviews.group_by(&:message_id)

      patchsets.each_with_object({}) do |(topic_id, sets), out|
        summary = build(sets, by_message)
        out[topic_id] = summary if summary
      end
    end

    def self.build(patchsets, reviews_by_message)
      latest = patchsets.last
      chosen = patchsets.reverse_each.find { |p| reviews_by_message[p.message_id].present? }
      return nil unless chosen

      lines = sort_by_reviewer(reviews_by_message[chosen.message_id]).map { |r| line(r) }
      color = Colors.worst(lines.map(&:color)) || "green"

      TopicSummary.new(
        mode: chosen == latest ? :latest : :stale,
        color: color,
        badge: badge(lines, color),
        message_id: chosen.message_id,
        version: chosen.version,
        latest_version: latest.version,
        latest_message_id: latest.message_id,
        created_at: chosen.created_at,
        lines: lines
      )
    end

    def self.sort_by_reviewer(reviews)
      reviews.sort_by { |r| [ r.agentic_reviewer.name.downcase, r.id ] }
    end

    def self.line(review)
      reviewer = review.agentic_reviewer
      Line.new(
        reviewer_name: reviewer.name,
        owner_name: reviewer.owner_name,
        verdict: review.verdict,
        verdict_color: review.verdict_color,
        color: review.color,
        counts: review.counts,
        url: review.url
      )
    end

    # Count of findings at the worst color; "!" when that color comes only from a verdict.
    def self.badge(lines, color)
      return nil if color == "green"

      n = lines.sum do |l|
        Array(l.counts).sum { |row| row["color"] == color ? row["count"].to_i : 0 }
      end
      n.positive? ? n : "!"
    end
  end
end
