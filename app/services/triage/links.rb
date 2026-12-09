module Triage
  module Links
    MECHANICAL = %w[same_fix same_signature].freeze
    ASSERT = "assert: ".freeze
    FIX_KEY = "coalesce(commits.cherry_picked_from_sha, commits.sha, triage_commits.sha)".freeze
    CURRENT = <<~SQL.squish.freeze
      triage_runs.status = 'done' AND NOT EXISTS (
        SELECT 1 FROM triage_runs newer
        WHERE newer.topic_id = triage_runs.topic_id AND newer.status = 'done'
          AND (newer.created_at, newer.id) > (triage_runs.created_at, triage_runs.id))
    SQL

    module_function

    def sync!(run, result: run.result, test_topic_id: run.test_topic_id)
      wanted = agent_links(run, result, test_topic_id) + fix_links(run) + signature_links(run)
      stored = wanted.map do |other_id, evidence, source, details|
        link = TriageLink.upsert_pair!(run.topic_id, other_id, evidence:, source:, run:, details:)
        log_change(run.topic_id, other_id, link) if link&.saved_changes?
        [ other_id, link&.id ]
      end.select(&:last)
      mechanical = wanted.select { |_, evidence| MECHANICAL.include?(evidence) }.map(&:first)
      pairs = stored.uniq(&:first)
      rows = TriageLink.where(id: pairs.map(&:last)).index_by(&:id)
      pairs.map do |other_id, id|
        rows[id].tap { |link| link.mechanical = mechanical.include?(other_id) }
      end
    end

    def log_change(topic_id, other_id, link)
      Bugs::Log.record!(topic_id: topic_id, kind: "llm_link", diff: { "other_topic_id" => other_id, "evidence" => link.evidence })
      Bugs::Log.record!(topic_id: other_id, kind: "llm_link", diff: { "other_topic_id" => topic_id, "evidence" => link.evidence })
    end
    private_class_method :log_change

    def mechanical_to_held?(links)
      mech = links.select(&:mechanical)
      return false if mech.empty?

      TriageHold.active.exists?(topic_id: mech.flat_map { |l| [ l.topic_id, l.other_topic_id ] })
    end

    def agent_links(run, result, test_topic_id)
      entries = Array(result["same_as"]).select { |e| e["topic_id"] != run.topic_id }
      valid = linkable(([ test_topic_id ] + entries.map { |e| e["topic_id"] }).compact, run.topic_id)
      links = []
      links << [ test_topic_id, "same_test", "agent", {} ] if valid.include?(test_topic_id)
      entries.each do |e|
        next unless valid.include?(e["topic_id"])

        evidence = e["evidence"] == "same_test" && e["topic_id"] == test_topic_id ? "same_test" : "judged"
        links << [ e["topic_id"], evidence, "agent", { "reason" => e["reason"] } ]
      end
      links
    end
    private_class_method :agent_links

    def linkable(ids, own_id)
      ids = ids.select { |id| id.is_a?(Integer) } - [ own_id ]
      return [] if ids.empty?

      Topic.active.where(id: ids).where(id: TriageRun.where(CURRENT).where(topic_id: ids).select(:topic_id)).pluck(:id)
    end
    private_class_method :linkable

    def matches_held?(run)
      held_runs = TriageRun.done.where(topic_id: TriageHold.active.select(:topic_id)).where.not(topic_id: run.topic_id)
      asserts = run_asserts(run)
      return true if asserts.any? && TriageCheck.where(triage_run_id: held_runs.select(:id))
                                                .exists?([ "triage_checks.signature->>'crash' IN (?)", asserts ])

      keys = fix_keys(run)
      keys.any? && fixes.where(triage_run_id: held_runs.select(:id)).exists?([ "#{FIX_KEY} IN (?)", keys ])
    end

    def fixes
      TriageCommit.left_joins(:commit).where(role: "fix", found_by: "bisect")
    end
    private_class_method :fixes

    def fix_keys(run)
      fixes.where(triage_run_id: run.id).distinct.pluck(Arel.sql(FIX_KEY))
    end
    private_class_method :fix_keys

    def run_asserts(run)
      TriageCheck.where(triage_run_id: run.id).distinct.pluck(Arel.sql("signature->>'crash'"))
                 .select { |c| c&.start_with?(ASSERT) }
    end
    private_class_method :run_asserts

    def fix_links(run)
      keys = fix_keys(run)
      return [] if keys.empty?

      fixes.joins(:triage_run).merge(TriageRun.where(CURRENT))
           .where("#{FIX_KEY} IN (?)", keys).where.not(topic_id: run.topic_id)
           .where(topic_id: Topic.active.select(:id))
           .order(:topic_id, Arel.sql(FIX_KEY)).distinct.pluck(:topic_id, Arel.sql(FIX_KEY))
           .uniq(&:first).map { |topic_id, sha| [ topic_id, "same_fix", "server", { "sha" => sha } ] }
    end
    private_class_method :fix_links

    def signature_links(run)
      asserts = run_asserts(run)
      return [] if asserts.empty?

      rows = TriageCheck.joins(:triage_run).merge(TriageRun.where(CURRENT))
                        .where("triage_checks.signature->>'crash' IN (?)", asserts)
                        .where.not(topic_id: run.topic_id).where(topic_id: Topic.active.select(:id))
                        .order(:topic_id).distinct.pluck(:topic_id, :triage_run_id, Arel.sql("triage_checks.signature->>'crash'"))
      first = rows.uniq(&:first)
      mine = introduced_shas([ run.id ])[run.id].to_a
      theirs = introduced_shas(first.map { |_, run_id, _| run_id })
      first.map do |topic_id, run_id, crash|
        same = (mine & theirs[run_id].to_a).any?
        [ topic_id, "same_signature", "server", { "assert" => crash, "introduced_same" => same } ]
      end
    end
    private_class_method :signature_links

    def introduced_shas(run_ids)
      rows = TriageCommit.where(triage_run_id: run_ids, role: "introduced").pluck(:triage_run_id, :sha)
      rows.group_by(&:first).transform_values { |r| r.map(&:last) }
    end
    private_class_method :introduced_shas
  end
end
