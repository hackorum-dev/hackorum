require "json"

module Lineage
  # One-off: Task 3b now runs in full mode only, so suggested reviewers saved
  # by other runs go: verdict review rows, llm reviewer credits, raw results.
  class SuggestedReviewersDrop
    KEEP_MODE = "full".freeze

    def verdicts
      @verdicts ||= CommitVerdict.joins(:patchset_run).where.not(patchset_runs: { mode: KEEP_MODE })
                                 .where("commit_verdicts.reviews @> ?", [ { source: "llm" } ].to_json).to_a
    end

    def credits
      kept = PatchsetRun.done.where(mode: KEEP_MODE).select(:topic_id)
      CommitPerson.llm.where(role: "reviewer").where("topic_id IS NULL OR topic_id NOT IN (?)", kept)
    end

    def runs
      PatchsetRun.where.not(mode: KEEP_MODE).where("raw_result::text LIKE ?", '%"suggested_reviews"%')
    end

    def plan
      { verdicts: verdicts.size, entries: verdicts.sum { |v| llm(v).size }, credits: credits.count, runs: runs.count }
    end

    def apply!(log: nil)
      result = nil
      CommitVerdict.transaction do
        verdicts.each do |v|
          log&.puts(JSON.generate(verdict_id: v.id, dropped: llm(v)))
          rows = v.reviews - llm(v)
          v.update_columns(reviews: rows, **CommitterReviews.counts(rows))
        end
        credits.each { |c| log&.puts(JSON.generate(commit_person: c.attributes)) }
        dropped = credits.delete_all
        patched = 0
        runs.find_each do |run|
          raw = strip(run.raw_result.deep_dup)
          next if raw == run.raw_result

          log&.puts(JSON.generate(run_id: run.id, raw_result_was: run.raw_result))
          run.update_columns(raw_result: raw)
          patched += 1
        end
        mirrored = CommitterReviews.mirror(CommitVerdict.where(id: verdicts.map(&:id))).size
        result = { verdicts: verdicts.size, credits: dropped, runs: patched, mirrored: mirrored }
      end
      result
    end

    private

    def llm(verdict) = Array(verdict.reviews).select { |r| r["source"] == "llm" }

    def strip(raw)
      [ raw, raw["update"] ].compact.each do |r|
        (Array(r["verdicts"]) + Array(r["extra_commits"])).each { |e| e.delete("suggested_reviews") if e.is_a?(Hash) }
      end
      raw
    end
  end
end
