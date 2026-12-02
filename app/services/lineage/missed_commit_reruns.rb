module Lineage
  # Lineage runs that skipped the commit search but should not have: the thread
  # predates Queue::CUTOFF, or its story says a patch landed.
  class MissedCommitReruns
    LANDED_RE = /
      \[commit: |
      post-commit |
      \b(?:has|had|was|were|been)\ (?:pushed|committed)\b(?!\ (?:to|down|back)\b) |
      \b(?:pushed|committed)\ (?:it|this|that|the\ (?:patch|fix|change|series|first|remaining))\b |
      \b(?:intention|plans?|planned)\ to\ push\b |
      \bwill\ push\b
    /ix

    # -> [[run, reason]], reason "before_cutoff" or "landed"
    def self.candidates
      runs = PatchsetRun.where(id: current_lineage_ids).order(:id).to_a
      firsts = Message.where(topic_id: runs.map(&:topic_id), is_patch_submission: true)
                      .group(:topic_id).minimum(:created_at)
      runs.filter_map do |run|
        reason = reason(run, firsts[run.topic_id])
        [ run, reason ] if reason
      end
    end

    def self.reason(run, first_patch_at)
      return "before_cutoff" if first_patch_at && first_patch_at < Queue::CUTOFF
      "landed" if run.story.to_s.match?(LANDED_RE)
    end

    def self.request!(runs) = PatchsetRun.where(id: runs.map(&:id)).update_all(rerun_requested_at: Time.current)

    def self.current_lineage_ids
      newest = PatchsetRun.where.not(status: "queued")
                          .select("DISTINCT ON (topic_id) id, status, mode, rerun_requested_at")
                          .order(:topic_id, created_at: :desc, id: :desc)
      PatchsetRun.from(newest, :patchset_runs).where(status: "done", mode: "lineage", rerun_requested_at: nil).pluck(:id)
    end
    private_class_method :reason, :current_lineage_ids
  end
end
