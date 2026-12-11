module PatchCi
  # How old is the master this patchset was applied on. Deliberately separate
  # from BranchHealth: that one answers "will the orchestrator do something
  # about this row", this one answers "can I trust the result against today's
  # master". A facet for the same reason - the tier has to be filterable, not
  # just renderable.
  class BaseFreshness < TierFacet
    TIERS = %w[recent stale ancient unknown].freeze
    COLUMN = "base_tier".freeze
    BLIND = "unknown".freeze

    private

    # the recent/stale boundary is the same decision as BranchHealth's
    # stale_cutoff - keep the two in step
    def dated_sql
      ActiveRecord::Base.sanitize_sql_array(
        [ <<~SQL, stale_cutoff: cutoff(Config::REBASE_AFTER_DAYS), ancient_cutoff: cutoff(Config::ANCIENT_AFTER_DAYS) ]
          CASE
            WHEN patch_branches.base_committed_at IS NULL THEN 'unknown'
            WHEN patch_branches.base_committed_at >= :stale_cutoff THEN 'recent'
            WHEN patch_branches.base_committed_at >= :ancient_cutoff THEN 'stale'
            ELSE 'ancient'
          END
        SQL
      )
    end

    def cutoff(days)
      @repo_state.master_committed_at - days.days
    end
  end
end
