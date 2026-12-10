module AgenticReviewsHelper
  def agentic_pill(text, color)
    content_tag(:span, text, class: "agentic-pill agentic-#{color}")
  end

  def agentic_chips(counts)
    chips = Array(counts).filter_map do |row|
      next unless row["count"].to_i.positive?

      content_tag(:span, class: "agentic-chip agentic-#{row['color']}") do
        safe_join([ content_tag(:b, row["count"]), " ", row["category"] ])
      end
    end
    chips.empty? ? "".html_safe : content_tag(:span, safe_join(chips, " "), class: "agentic-chips")
  end

  def agentic_worst_label(summary)
    rows = summary.lines.flat_map { |l| Array(l.counts) }
                  .select { |r| r["color"] == summary.color && r["count"].to_i.positive? }
    return rows.max_by { |r| r["count"].to_i }["category"] if rows.any?

    summary.lines.find { |l| l.verdict.present? && (l.verdict_color || l.color) == summary.color }&.verdict ||
      summary.lines.find { |l| l.verdict.present? }&.verdict || "no findings"
  end

  # verdict, else the biggest category in the review color
  def agentic_review_label(line)
    return line.verdict if line.verdict.present?

    worst = Array(line.counts).select { |r| r["count"].to_i.positive? && r["color"] == line.color }
                              .max_by { |r| r["count"].to_i }
    worst ? worst["category"] : "no findings"
  end

  def agentic_side_pills(line)
    color = line.verdict.present? ? (line.verdict_color || line.color) : line.color
    agentic_pill(agentic_review_label(line), color)
  end

  # a review shown alone uses its overall color; next to count chips the verdict color wins
  def agentic_standalone_color(line)
    line.color
  end

  def agentic_standalone_pill(line)
    agentic_pill(agentic_review_label(line), agentic_standalone_color(line))
  end

  def agentic_mini(color, text = nil, title:)
    content_tag(:span, class: "agentic-mini agentic-#{color}", title: title) do
      safe_join([ content_tag(:i, nil, class: "fa-solid fa-robot", "aria-hidden": "true"), text ].compact, " ")
    end
  end
end
