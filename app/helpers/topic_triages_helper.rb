module TopicTriagesHelper
  HELD_LABELS = { "security" => "held: security" }.freeze
  EVIDENCE_LABELS = { "same_fix" => "same fix", "same_test" => "same test", "same_signature" => "same failure", "judged" => "judged by the agent", "human" => "same bug (human)" }.freeze

  def triage_dialog_subtitle(run)
    model = [ run.model, ("#{run.effort} effort" if run.effort.present?) ].compact_blank.join(", ")
    [ "LLM run ##{run.id}", model.presence, (run.finished_at || run.created_at)&.strftime("%-d %b %Y") ].compact.join(" - ")
  end

  def triage_also(run, commits)
    version = commits.find { |c| c[:role] == "introduced" && c[:version].present? }&.dig(:version)
    regression = version ? "regression in #{version}" : "regression"
    [
      (regression if run.regression),
      Triage::Ingestor::REPRO_TAG[run.repro_status]&.tr("-", " "),
      ("hardening" if run.hardening),
      ("has test" if run.has_test)
    ].compact
  end

  def triage_verdict_line(verdict, impact)
    [ triage_words(verdict).upcase_first.presence, ("#{impact} impact" if impact.present?) ].compact.join(", ")
  end

  def triage_commit_line(c)
    sha = c[:commit] ? link_to(triage_sha(c[:sha]), commit_web_url(c[:commit].sha), target: "_blank", rel: "noopener") : tag.code(triage_sha(c[:sha]))
    safe_join([
      sha,
      (" #{c[:commit].subject}" if c[:commit]),
      (" (#{c[:version]})" if c[:version].present?),
      tag.span(", found by #{c[:found_by]}", class: "triage-muted")
    ].compact)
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
