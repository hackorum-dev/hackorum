module TopicTriagesHelper
  HELD_LABELS = { "security" => "held: security", "dry" => "held: dry run, not public" }.freeze
  EVIDENCE_LABELS = { "same_fix" => "same fix", "same_test" => "same test", "same_signature" => "same failure", "judged" => "judged by the agent" }.freeze

  def triage_headline(header)
    model = [ header[:model], header[:effort] ].compact_blank.join("-")
    [ "Triage", header[:date]&.strftime("%Y-%m-%d"), model.presence, "run #{header[:run_id]}" ].compact.join(" - ")
  end

  def triage_tag_line(tags)
    tags.map { |t| t.tr("-", " ") }.join(" - ").upcase_first
  end

  def triage_held_label(run)
    HELD_LABELS[run.held] unless run.published?
  end

  def triage_cell_text(check)
    text = check.outcome == "fail" ? "FAIL" : check.outcome
    check.custom ? "#{text}*" : text
  end

  def triage_cell_class(check)
    "is-#{check.outcome.delete('/')}"
  end

  def triage_sha(sha)
    sha.to_s.first(11)
  end

  def triage_words(value)
    value.to_s.tr("_", " ")
  end

  def triage_evidence(evidence)
    EVIDENCE_LABELS.fetch(evidence, triage_words(evidence))
  end

  def triage_link_detail(details)
    return nil unless details.is_a?(Hash)

    if details["sha"].present?
      "fixed by #{triage_sha(details['sha'])}"
    elsif details["assert"].present?
      details["assert"].to_s
    elsif details["reason"].present?
      details["reason"].to_s
    end
  end

  def triage_custom_build(build)
    opts = Array.wrap(build["opts"]).grep(String)
    patches = Array.wrap(build["patches"]).grep(String).map { |p| File.basename(p) }
    [
      [ build["base"], build["flavor"] ].grep(String).join(" ").presence,
      ("options #{opts.join(' ')}" if opts.any?),
      ("patches #{patches.join(', ')}" if patches.any?),
      ("failed" if build["ok"] == false)
    ].compact.join(", ")
  end

  def triage_security_reason(run)
    security = run.result["security"] if run&.result.is_a?(Hash)
    reason = security["reason"] if security.is_a?(Hash)
    reason if reason.is_a?(String) && reason.present?
  end
end
