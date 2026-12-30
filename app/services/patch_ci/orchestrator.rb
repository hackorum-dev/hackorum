module PatchCi
  # The whole pipeline, one cycle at a time. Every collaborator is injected;
  # bin/orchestrator does the wiring.
  class Orchestrator
    GUARD_AND_PUSH_BUDGET = 150
    GUARD_PREP_BUDGET = 30

    def initialize(client:, pusher:, guard:, apply_one:, result_refs:, pruner:,
                   repo:, master_sync:, slug_sync: nil,
                   budget: Config::BUDGET, max_pushes: nil, dry_run: false,
                   planner_factory: ->(state) { Planner.new(repo_state: state) },
                   heartbeat: -> { }, stop_requested: -> { false })
      @client = client
      @pusher = pusher
      @guard = guard
      @apply_one = apply_one
      @result_refs = result_refs
      @pruner = pruner
      @repo = repo
      @master_sync = master_sync
      @slug_sync = slug_sync
      @budget = budget
      @max_pushes = max_pushes
      @dry_run = dry_run
      @planner_factory = planner_factory
      @heartbeat = heartbeat
      @stop_requested = stop_requested
      @total_pushed = 0
      @failed = 0
      @fetch_failed = false
      @mirror_error = nil
      @skip_applies = false
    end

    def cycle
      @failed = 0
      @first_error = nil
      @skip_applies = false
      # before anything that can fail on the network: an era image landing must
      # unstrand its rows even on a cycle where GitHub is down
      @era_skips_cleared = @dry_run ? 0 : EraSkipReset.new.call
      state = refresh_repo_state!
      @heartbeat.call

      runs = unrecorded(@client.runs)
      wanted_ids = runs.select { |r| r.completed? && r.conclusion != "cancelled" }
                       .map { |r| r.id.to_i }.uniq

      refs_ok, skipped_ids, absent_ids, terminal_errors, stale_reason = fetch_result_refs(wanted_ids)
      ingested = {}
      if refs_ok
        begin
          read_ids = wanted_ids.reject do |id|
            skipped_ids.include?(id) || absent_ids.include?(id) || terminal_errors.key?(id)
          end
          payloads = read_ids.empty? ? {} : @result_refs.payloads(only: read_ids)
          terminal_errors.each do |run_id, msg|
            payloads[run_id] = ResultRefs::TerminalError.new(message: msg)
          end
          ingest_runs = runs.reject { |r| skipped_ids.include?(r.id.to_i) }
          ingested = Ingestor.new(payloads: payloads).ingest(ingest_runs)
        rescue ResultRefs::ReadError => e
          # abnormal batch output is a failed read, not "no payloads": ingesting
          # then records infra_error for runs that reported fine
          refs_ok = false
          stale_reason = e.message
        end
      end
      # results stop landing on the site while this holds - never in silence
      warn "result refs stale (#{stale_reason}), no ingest this cycle" unless refs_ok
      # same guard as ingest: a broken ref fetch for 48h+ must not mass-mark
      # every waiting branch as infra_error; and a dry run must not write
      StuckRunMarker.new.call if refs_ok && !@dry_run
      protected_ids = pruner_protected_ids(runs, skipped_ids)
      pruned = (refs_ok && !@dry_run) ? prune_refs(protected_ids) : 0
      @heartbeat.call

      unseen = unseen_pushes
      in_flight = @client.in_flight_count + unseen
      free = [ [ @budget - in_flight, 0 ].max, remaining_pushes ].min

      pushed = 0
      if free.positive? && !@stop_requested.call
        # headroom: guard rejections and failed master probes consume items
        # without consuming slots
        items = @planner_factory.call(state).plan(limit: free * Config::PLAN_HEADROOM)
        items.each do |item|
          break if pushed >= free || @stop_requested.call
          if @skip_applies && (item.kind == :new_version || item.kind == :rebase)
            next
          end
          begin
            pushed += 1 if execute(item, state.master_sha)
            if @apply_one.respond_to?(:worktree_unhealthy?) && @apply_one.worktree_unhealthy?
              @skip_applies = true
            end
          ensure
            @heartbeat.call
          end
        end
      end
      @total_pushed += pushed
      slugs_synced = @stop_requested.call ? false : sync_slugs
      warn "#{@failed} item(s) failed this cycle, first: #{@first_error}" if @failed.positive?

      DashboardBroadcast.refresh! unless @dry_run

      { in_flight: in_flight, unseen: unseen, free_slots: free, pushed: pushed, slugs_synced: slugs_synced, failed: @failed,
        pruned: pruned, era_skips_cleared: @era_skips_cleared, ingested: ingested,
        refs_stale: !refs_ok, fetch_failed: @fetch_failed, mirror_error: @mirror_error,
        error: nil }
    rescue GithubClient::Error => e
      # not knowing what is in flight must never be read as "nothing is".
      # the counters read zero even when the fetch and ingest above already
      # happened: the error path reports the cycle as a loss, on purpose
      { in_flight: nil, free_slots: 0, pushed: 0, slugs_synced: false, failed: 0, pruned: 0,
        era_skips_cleared: @era_skips_cleared, ingested: {}, refs_stale: true,
        fetch_failed: @fetch_failed, mirror_error: @mirror_error, error: e.message }
    end

    private

    def fetch_result_refs(wanted_ids)
      if @result_refs.respond_to?(:fetch_for!)
        res = @result_refs.fetch_for!(wanted_ids)
        return [
          res.success?,
          res.skipped_ids || Set.new,
          res.absent_ids || Set.new,
          res.terminal_errors || {},
          res.error || "ref fetch failed"
        ]
      end

      ok = @result_refs.fetch!.success?
      [ ok, Set.new, Set.new, {}, "ref fetch failed" ]
    end

    def pruner_protected_ids(runs, skipped_ids)
      protected = skipped_ids.dup
      return protected.to_a if runs.empty?

      run_ids = runs.map { |r| r.id.to_i }.uniq
      settled = PatchCiRun.settled_keys(run_ids)
      cancelled = PatchCiRun.where(github_run_id: run_ids, status: "cancelled")
                            .pluck(:github_run_id, :run_attempt).to_set

      runs.each do |run|
        key = [ run.id.to_i, run.attempt.to_i ]
        next if settled.include?(key)
        next if run.completed? && run.conclusion == "cancelled" && cancelled.include?(key)

        protected << run.id.to_i
      end
      protected.to_a
    end

    def prune_refs(protected_ids)
      @pruner.prune!(exclude_run_ids: protected_ids)
    end

    # without this the whole runs window gets cat-filed and re-parsed every 60s forever
    def unrecorded(runs)
      return runs if runs.empty?

      settled = PatchCiRun.settled_keys(runs.map { |run| run.id.to_i })
      runs.reject { |run| settled.include?([ run.id.to_i, run.attempt.to_i ]) }
    end

    # a dry run against a warm DB touches neither the network nor the state
    # row: fetched_at is what the dashboard reads as "the orchestrator is
    # alive", and a dry run is not that. A first ever run still has to fetch,
    # or there is no master to plan against.
    def refresh_repo_state!
      @fetch_failed = false
      @mirror_error = nil
      existing = PatchCiRepoState.current
      return existing if @dry_run && existing

      result = @master_sync.call
      @fetch_failed = result.fetch_failed
      @mirror_error = result.mirror_error
      PatchCiRepoState.refresh!(master_sha: result.sha,
                                master_committed_at: @repo.commit_time(result.sha),
                                master_commit_height: @repo.commit_height(result.sha))
    end

    # pushed, but no run seen for it yet. github's own count cannot see these,
    # so on a silent event drop it stays low while pushes vanish
    def unseen_pushes
      PatchBranch.where(ci_status: "pushed_awaiting_ci")
                 .where(pushed_at: Config::UNSEEN_PUSH_HOURS.hours.ago..)
                 .count
    end

    def remaining_pushes
      @max_pushes ? [ @max_pushes - @total_pushed, 0 ].max : Float::INFINITY
    end

    # a sync error counts as a failure but must not stop the cycle
    def sync_slugs
      return false if @dry_run || @slug_sync.nil?

      result = @slug_sync.call
      if result.error
        @failed += 1
        @first_error ||= "slug sync: #{result.error}"
      end
      result.pushed
    rescue StandardError => e
      @failed += 1
      @first_error ||= "slug sync: #{e.class}: #{e.message}"
      false
    end

    def execute(item, master_sha)
      if @dry_run
        puts "[dry-run] #{item.kind} #{item.patch_branch&.branch_name || "message #{item.message.id}"}"
        return false
      end

      case item.kind
      when :backfill then guard_and_push(item.patch_branch)
      when :new_version then new_version(item, master_sha)
      when :rebase then rebase(item.patch_branch, master_sha)
      end
    rescue StandardError => e
      # one bad item must not kill the cycle, but it must not vanish either
      @failed += 1
      @first_error ||= "#{item.kind}: #{e.class}: #{e.message}"
      Rails.logger.error("orchestrator: #{item.kind} item failed: #{e.class}: #{e.message}")
      false
    end

    def new_version(item, master_sha)
      outcome, row = apply(item.message.id, master_sha: master_sha)
      return count_infra_failure(item.kind) if outcome == :infra_failed
      return false unless row&.persisted? && row.status == "applied"
      @heartbeat.call
      return false if @stop_requested.call
      guard_and_push(row)
    end

    def rebase(row, master_sha)
      # master_only bypasses skippable? by design (a rebase input always looks
      # skippable), so one force: false ApplyOne serves both call shapes
      outcome, _row = apply(row.message_id, master_sha: master_sha, master_only: true)
      return count_infra_failure(:rebase) if outcome == :infra_failed
      return false unless outcome == :applied_on_master
      @heartbeat.call
      guard_and_push(row)
    end

    # An infra failure writes nothing to the row on purpose, so the cycle line is
    # the only place it can surface. Also skip remaining apply items this cycle
    # so the next cycle's ensure_worktree! and lock cleanup can repair it.
    def count_infra_failure(kind)
      @skip_applies = true
      @failed += 1
      @first_error ||= "#{kind}: infra failure, nothing recorded on the row"
      false
    end

    # the [:error] seam: an exception out of an apply belongs on the row, and
    # persist_error is mode-aware, so a probe cannot rewrite a healthy branch
    def apply(message_id, **kwargs)
      @apply_one.call(message_id, **kwargs)
    rescue StandardError => e
      save_error = @apply_one.persist_error(e)
      Rails.logger.error("orchestrator: persist_error failed: #{save_error.message}") if save_error
      raise
    end

    def guard_and_push(row)
      PatchBranches::GitRepo.with_deadline(GUARD_AND_PUSH_BUDGET) do
        PatchBranches::GitRepo.with_prep_deadline(GUARD_PREP_BUDGET) do
          # the row was read when the cycle planned, and an earlier item in the
          # same cycle may have superseded it since (or a probe moved its base).
          # The guard is only the last line of defense if it reads current columns.
          row.reload
          reason = PatchBranches::GitRepo.with_deadline_at(PatchBranches::GitRepo.current_prep_deadline) do
            @guard.check(row)
          end
          if reason
            # a post-probe rejection still records ci_none: visible in wont_retry
            # beats silently stranded
            @pusher.skip(row, reason)
            return false
          end
          return false unless @pusher.push(row)

          # tied to the push, not to the tier that produced it: a new_version whose
          # push failed comes back through backfill later, and that retry has to
          # retire the old row too or the topic keeps two current rows forever
          PatchBranch.retire_older!(row.topic_id)
          true
        end
      end
    end
  end
end
