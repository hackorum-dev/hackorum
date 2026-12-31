module PatchCi
  # refs/hackorum-ci/* grows forever otherwise; drop what is safely ingested
  # (or terminally failed) and old enough that nobody needs to re-read it.
  class ResultRefPruner
    DEFAULT_LIMIT = 100

    def initialize(repo, remote: "origin")
      @repo = repo
      @remote = remote
    end

    # Lists local refs itself and also prunes remote-only refs for settled
    # terminal-ingest-error runs (e.g. fetch timeouts that never downloaded
    # locally). Excludes any github_run_id observed as unsettled or deferred
    # in the current cycle.
    def prune!(limit: DEFAULT_LIMIT, exclude_run_ids: [])
      listing = @repo.run("for-each-ref", "--format=%(refname)", ResultRefs::NAMESPACE)
      return 0 unless listing.success?

      excluded = exclude_run_ids.filter_map { |id| ResultRefs.positive_run_id(id) }.uniq
      excluded_set = excluded.to_set

      refs_by_run_id = Hash.new { |h, k| h[k] = [] }
      listing.stdout.split("\n").each do |ref|
        id = ResultRefs.run_id_for(ref)
        refs_by_run_id[id] << ref unless id.zero?
      end

      local_candidates = refs_by_run_id.keys.reject { |id| excluded_set.include?(id) }
      local_ids = local_candidates.empty? ? [] : prunable_local_ids(local_candidates, limit)

      remaining = limit - local_ids.size
      remote_only = if remaining.positive?
                      prunable_remote_only_runs((excluded + refs_by_run_id.keys).uniq, remaining)
      else
                      []
      end

      valid_remote_only = remote_only.select { |id, branch| id.positive? && ResultRefs.valid_branch?(branch) }
      remote_only_ids = valid_remote_only.map(&:first)
      all_ids = local_ids + remote_only_ids
      return 0 if all_ids.empty?

      local_refs = local_ids.flat_map { |id| refs_by_run_id[id] }
      remote_only_refs = valid_remote_only.map { |id, branch| ResultRefs.ref_for(branch, id) }
      remote_refs = (local_refs + remote_only_refs).uniq
      # refspecs stay fully qualified: a short name hard-errors when the remote
      # ref is already gone, a qualified one only warns and exits 0
      return 0 unless @repo.run("push", @remote, *remote_refs.map { |ref| ":#{ref}" },
                                timeout: PatchBranches::GitRepo::NETWORK_TIMEOUT).success?

      if local_refs.any?
        deletes = local_refs.map { |ref| "delete #{ref}\n" }.join
        return 0 unless @repo.run("update-ref", "--stdin", stdin: deletes).success?
      end

      mark_terminal_refs_pruned!(all_ids)
      all_ids.size
    end

    private

    def prunable_local_ids(run_ids, limit)
      cutoff = Config::RESULT_REF_KEEP_DAYS.days.ago
      sql = ActiveRecord::Base.sanitize_sql_array([ <<~SQL, run_ids: run_ids, terminal: PatchCiRun::TERMINAL_STATUSES, cutoff: cutoff, limit: limit ])
        WITH newest AS (
          SELECT DISTINCT ON (github_run_id)
            github_run_id, patch_branch_id, head_sha, status, payload, completed_at
          FROM patch_ci_runs
          WHERE github_run_id IN (:run_ids)
          ORDER BY github_run_id, run_attempt DESC
        )
        SELECT newest.github_run_id
        FROM newest
        JOIN patch_branches pb ON pb.id = newest.patch_branch_id
        LEFT JOIN patch_ci_runs promoted ON promoted.id = pb.latest_ci_run_id
        WHERE newest.status IN (:terminal)
          AND newest.completed_at < :cutoff
          AND (
            newest.status = 'cancelled'
            OR (
              newest.payload IS NOT NULL
              AND (
                NOT (newest.payload ? 'ingest_error')
                OR newest.payload ->> 'terminal_ingest_error' = 'true'
              )
              AND (
                promoted.head_sha IS NOT DISTINCT FROM newest.head_sha
                OR pb.pushed_head_sha IS DISTINCT FROM newest.head_sha
              )
            )
          )
          AND NOT EXISTS (
            SELECT 1 FROM patch_ci_runs live
            WHERE live.github_run_id = newest.github_run_id
              AND live.status NOT IN (:terminal)
          )
        ORDER BY newest.completed_at ASC, newest.github_run_id ASC
        LIMIT :limit
      SQL

      PatchCiRun.connection.select_values(sql).map(&:to_i)
    end

    def prunable_remote_only_runs(excluded_ids, limit)
      cutoff = Config::RESULT_REF_KEEP_DAYS.days.ago
      exclude_clause = excluded_ids.any? ? "AND newest.github_run_id NOT IN (:excluded)" : ""
      sql = ActiveRecord::Base.sanitize_sql_array([ <<~SQL, excluded: excluded_ids, terminal: PatchCiRun::TERMINAL_STATUSES, cutoff: cutoff, limit: limit ])
        WITH newest AS (
          SELECT DISTINCT ON (github_run_id)
            github_run_id, patch_branch_id, head_sha, status, payload, completed_at
          FROM patch_ci_runs
          WHERE github_run_id IN (
            SELECT DISTINCT github_run_id
            FROM patch_ci_runs
            WHERE payload ->> 'terminal_ingest_error' = 'true'
              AND COALESCE(payload ->> 'ref_pruned', 'false') != 'true'
          )
          ORDER BY github_run_id, run_attempt DESC
        )
        SELECT newest.github_run_id, pb.branch_name
        FROM newest
        JOIN patch_branches pb ON pb.id = newest.patch_branch_id
        LEFT JOIN patch_ci_runs promoted ON promoted.id = pb.latest_ci_run_id
        WHERE newest.status IN (:terminal)
          AND newest.completed_at < :cutoff
          #{exclude_clause}
          AND (
            newest.status = 'cancelled'
            OR (
              newest.payload IS NOT NULL
              AND (
                NOT (newest.payload ? 'ingest_error')
                OR newest.payload ->> 'terminal_ingest_error' = 'true'
              )
              AND (
                promoted.head_sha IS NOT DISTINCT FROM newest.head_sha
                OR pb.pushed_head_sha IS DISTINCT FROM newest.head_sha
              )
            )
          )
          AND NOT EXISTS (
            SELECT 1 FROM patch_ci_runs live
            WHERE live.github_run_id = newest.github_run_id
              AND live.status NOT IN (:terminal)
          )
        ORDER BY newest.completed_at ASC, newest.github_run_id ASC
        LIMIT :limit
      SQL

      PatchCiRun.connection.select_rows(sql).map { |id, branch| [ id.to_i, branch ] }
    end

    def mark_terminal_refs_pruned!(run_ids)
      PatchCiRun.where(github_run_id: run_ids)
                .where("payload ->> 'terminal_ingest_error' = 'true'")
                .where("COALESCE(payload ->> 'ref_pruned', 'false') != 'true'")
                .update_all("payload = payload || '{\"ref_pruned\": true}'::jsonb")
    end
  end
end
