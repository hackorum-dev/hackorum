module PatchCi
  # How recently this row was tried against master. Deliberately separate from
  # BranchHealth, which answers "what did the last attempt say" - this one
  # answers "how much should you trust that answer".
  #
  # The no-repo-state BLIND tier overstates, knowingly: 'never' is a claim
  # about the row, where BaseFreshness's 'unknown' says "cannot measure", so a
  # row with last_master_apply_at set still reports as never probed. There is
  # no unknown tier to fall back to and nothing else on the page is
  # trustworthy in that state either.
  class MasterCheck < TierFacet
    TIERS = %w[current behind overdue never].freeze
    COLUMN = "check_tier".freeze
    BLIND = "never".freeze

    # Rows a re-probe could tell us something new about: master has moved since
    # the last probe AND the throttle has expired. Sole owner of "due", so a
    # second copy of the clause cannot drift from Planner#rebase_scope, which is
    # its only caller - the dashboard reports the rebase tier's own depth.
    #
    # Not a TIERS value: 'current' already means "master has not moved", but
    # 'behind' spans both sides of the throttle, so due is a narrower question
    # than any single tier answers.
    #
    # Without a repo state there is no master to compare against, so nothing is
    # due - unlike the tier, which claims 'never'. Planner returns no plan at
    # all in that state, and this agrees with it.
    def due(relation)
      return relation.none unless @repo_state

      relation.where("patch_branches.last_master_apply_at IS NULL" \
                     " OR (patch_branches.last_master_apply_at < :master_at" \
                     " AND patch_branches.last_master_apply_at < :probe_cutoff)",
                     master_at: @repo_state.master_committed_at,
                     probe_cutoff: Config::MASTER_CHECK_AFTER_HOURS.hours.ago)
    end

    private

    # "master moved since the probe" is the >= :master_at test, not a separate
    # clause: a probe newer than master's own commit time cannot be improved by
    # re-running it, so a frozen master reads current forever and never raises
    # a false overdue.
    def dated_sql
      ActiveRecord::Base.sanitize_sql_array(
        [ <<~SQL, master_at: @repo_state.master_committed_at, warn_cutoff: warn_cutoff ]
          CASE
            WHEN patch_branches.last_master_apply_at IS NULL THEN 'never'
            WHEN patch_branches.last_master_apply_at >= :master_at THEN 'current'
            WHEN patch_branches.last_master_apply_at < :warn_cutoff THEN 'overdue'
            ELSE 'behind'
          END
        SQL
      )
    end

    # wall clock, not master's commit time: this is "how long since we last
    # looked", which the daily sweep is measured against. The memoized tier
    # freezes it, so with_tier/filter/counts on one instance agree on where
    # the window fell
    def warn_cutoff
      Config::MASTER_CHECK_WARN_HOURS.hours.ago
    end
  end
end
