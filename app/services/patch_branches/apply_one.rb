require "digest"
require "tmpdir"

module PatchBranches
  # One message end to end: extract, try master, detect base, apply, save.
  # The single writer of patch_branches rows (Runner fans out over this).
  class ApplyOne
    PROBE_PREFIX = "rebase_probe_".freeze
    MESSAGE_BUDGET = 180
    REBASE_BUDGET = 150
    IN_PROGRESS_REASON = "apply in progress or did not finish".freeze

    # exposed for callers that need the partial context of a failed call
    # (Runner turns it into an "error" row + counters)
    attr_reader :record, :message, :save_error

    def initialize(repo:, worktree:, force: false)
      @repo = repo
      @worktree = worktree
      @force = force
      @era = PatchCi::EraDetector.new(repo)
      @worktree_unhealthy = false
    end

    def worktree_unhealthy?
      !!@worktree_unhealthy
    end

    # -> [ outcome_symbol, PatchBranch or nil ]
    #
    # master_only probes master and nothing else: on success the row and the
    # branch move to the new master, on any failure only the master-attempt
    # columns are touched, so a probe can never damage a working branch or
    # hide its row from the planner.
    def call(message_id, master_sha:, master_only: false)
      reset_state
      @master_only = master_only
      @message = Message.includes(:topic).find(message_id)
      @branch_name = "t#{@message.topic_id}_#{@message.topic.chronological_index_of(@message)}"
      @record = PatchBranch.find_or_initialize_by(message_id: @message.id)

      if master_only
        # no row means no branch to rebase; building one is the normal path's
        # job, and a probe must never write a first version of a row - and a
        # lineage row is not a branch CI owns, so there is nothing to rebase
        # either
        return [ :skipped, @record ] unless @record.persisted? && !@record.lineage_only
        # already sitting on this master: re-applying would only churn the ref
        if @record.status == "applied" && @record.base_sha == master_sha
          return [ :already_current, @record ]
        end
      end

      record_provisional_attempt!

      budget = master_only ? REBASE_BUDGET : MESSAGE_BUDGET
      @attempt_deadline = GitRepo.monotonic_now + budget
      GitRepo.with_deadline_at(@attempt_deadline) do
        Dir.mktmpdir("patchset") do |dir|
          files = PatchsetExtractor.new(@message).extract(dir)
          content_hash = stream_content_hash(files)

          # a master probe is an explicit "try it again now", and its input
          # always looks skippable (applied row, unchanged patchset)
          return [ :skipped, @record ] if !master_only && skippable?(content_hash)

          applier = Applier.new(@worktree, repo: @repo)
          return apply_master_only(applier, files, master_sha, content_hash) if master_only

          apply_with_base_detection(applier, files, master_sha, content_hash)
        end
      end
    rescue PatchsetExtractor::Error => e
      @worktree_unhealthy = true if attempt_budget_exhausted?
      save_failure(failure_stage: "extract", failure_reason: e.message)
      [ :extract_failed, @record ]
    rescue GitRepo::TimeoutError => e
      @worktree_unhealthy = true if attempt_budget_exhausted?
      @worktree_unhealthy = true unless Applier.new(@worktree, repo: @repo).cleanup
      save_failure(failure_stage: "error", failure_reason: clip("timeout: #{e.message}"))
      [ @master_only ? :master_apply_error : :apply_error, @record ]
    end

    # Writes the "error" row for an exception raised out of #call (a probe only
    # gets its master-attempt columns touched). Returns the exception the save
    # itself died with, nil when the row was written.
    def persist_error(e)
      return nil unless @record && @message && @branch_name

      save_failure(failure_stage: "error",
                   failure_reason: clip("#{e.class}: #{e.message}\n#{e.backtrace.first(5).join("\n")}"))
      @save_error
    end

    private

    def reset_state
      @message = nil
      @branch_name = nil
      @record = nil
      @save_error = nil
      @master_only = false
      @provisional_revert = nil
      @first_real_write = false
      @worktree_unhealthy = false
      @attempt_deadline = nil
    end

    def attempt_budget_exhausted?
      !@attempt_deadline.nil? && GitRepo.monotonic_now >= @attempt_deadline
    end

    def stream_content_hash(files)
      digest = Digest::SHA256.new
      files.each { |f| digest.file(f) }
      digest.hexdigest
    end

    def interrupted_first_apply_retry?
      @record.persisted? && !@record.lineage_only &&
        @record.status == "failed" && @record.failure_stage == "error" &&
        @record.pushed_at.nil? && @record.interrupted_attempts.to_i.positive?
    end

    def record_provisional_attempt!
      if @master_only
        @provisional_revert = {
          mode: :probe,
          last_master_apply_at: @record.last_master_apply_at,
          interrupted_attempts: @record.interrupted_attempts,
          updated_at: @record.updated_at
        }
        @record.update!(last_master_apply_at: Time.current,
                        interrupted_attempts: @record.interrupted_attempts + 1)
        return
      end

      return unless @record.new_record? || @record.lineage_only || interrupted_first_apply_retry?

      @first_real_write = true
      if @record.new_record?
        @provisional_revert = { mode: :destroy }
      else
        @provisional_revert = {
          mode: :restore,
          attrs: @record.attributes.slice(
            "topic_id", "branch_name", "status", "failure_stage", "failure_reason",
            "conflict_files", "attempted_at", "lineage_only", "interrupted_attempts", "updated_at"
          )
        }
      end

      @record.assign_attributes(
        topic_id: @message.topic_id,
        branch_name: @branch_name,
        status: "failed",
        failure_stage: "error",
        failure_reason: IN_PROGRESS_REASON,
        conflict_files: [],
        attempted_at: Time.current,
        lineage_only: false,
        interrupted_attempts: @record.interrupted_attempts + 1
      )
      @record.save!
    end

    def revert_provisional!
      return unless @provisional_revert

      case @provisional_revert[:mode]
      when :destroy
        @record.destroy! if @record.persisted?
        @record = PatchBranch.new(message_id: @message.id)
      when :restore
        @record.update_columns(@provisional_revert[:attrs])
        @record.reload
      when :probe
        @record.update_columns(
          last_master_apply_at: @provisional_revert[:last_master_apply_at],
          interrupted_attempts: @provisional_revert[:interrupted_attempts],
          updated_at: @provisional_revert[:updated_at]
        )
        @record.reload
      end
      @provisional_revert = nil
    end

    def apply_with_base_detection(applier, files, master_sha, content_hash)
      master_result = applier.apply(master_sha, files, @branch_name,
                                    committed_at: @message.created_at, initial_prep: true)
      @worktree_unhealthy = true if master_result.worktree_dirty?

      if master_result.success?
        save(status: "applied", base_sha: master_sha, on_master: true,
             base_source: "master", content_hash: content_hash,
             master_attempt: applied_attempt(master_sha))
        return [ :applied_on_master, @record ]
      end

      # git never looked at the patch (or hit lock contention), so master did
      # not fail - revert the provisional write so the next cycle sees the row
      # exactly as it was.
      if master_result.infra?
        revert_provisional!
        return [ :infra_failed, @record ]
      end

      if master_result.resource_error?
        @worktree_unhealthy = true if attempt_budget_exhausted?
        save_failure(failure_stage: "error", failure_reason: clip(master_result.output),
                     content_hash: content_hash)
        return [ :apply_error, @record ]
      end

      # applied and changed nothing: not a conflict, so base detection has no
      # part to play - and an older base is not the answer either.
      return save_empty(master_result) if master_result.empty_result?

      detection = BaseCommitDetector
        .new(@repo, files, submission_date: @message.created_at)
        .detect

      if detection.nil?
        save(status: "failed", failure_stage: "base_detection",
             failure_reason: clip(master_result.output),
             conflict_files: master_result.conflict_files,
             content_hash: content_hash,
             master_attempt: failed_attempt(master_sha, master_result))
        return [ :no_base, @record ]
      end

      result = if detection.sha == master_sha
                 master_result
      else
                 applier.apply(detection.sha, files, @branch_name,
                               committed_at: @message.created_at, initial_prep: false)
      end
      @worktree_unhealthy = true if result.worktree_dirty?

      if result.success?
        save(status: "applied", base_sha: detection.sha, on_master: false,
             base_source: detection.source, content_hash: content_hash,
             master_attempt: failed_attempt(master_sha, master_result))
        [ :applied_on_base, @record ]
      elsif result.infra?
        revert_provisional!
        [ :infra_failed, @record ]
      elsif result.resource_error?
        @worktree_unhealthy = true if attempt_budget_exhausted?
        save_failure(failure_stage: "error", failure_reason: clip(result.output),
                     content_hash: content_hash)
        [ :apply_error, @record ]
      elsif result.empty_result?
        save_empty(result)
      else
        save(status: "failed", failure_stage: "apply", base_sha: detection.sha,
             base_source: detection.source, failure_reason: clip(result.output),
             conflict_files: result.conflict_files,
             content_hash: content_hash,
             master_attempt: failed_attempt(master_sha, master_result))
        [ :apply_failed, @record ]
      end
    end

    # Applier deletes the branch it was handed when an apply fails, so the
    # probe gets a scratch name and the real branch only moves on success.
    def apply_master_only(applier, files, master_sha, content_hash)
      probe = "#{PROBE_PREFIX}#{@branch_name}"
      result = applier.apply(master_sha, files, probe, committed_at: @message.created_at, initial_prep: true)
      @worktree_unhealthy = true if result.worktree_dirty?

      unless result.success?
        if result.infra?
          revert_provisional!
          return [ :infra_failed, @record ]
        end

        if result.resource_error?
          @worktree_unhealthy = true if attempt_budget_exhausted?
          touch_probe_stamp_only
          return [ :master_apply_error, @record ]
        end

        return save_empty(result) if result.empty_result?

        # no attempted_at bump on purpose: the row's own base was not retried,
        # only master was, and that has its own timestamp
        touch_master_apply_only(failed_attempt(master_sha, result))
        return [ :master_apply_failed, @record ]
      end

      # branch first, row second - not atomic. A crash in between leaves a
      # branch ahead of a stale row; last_master_apply_at is still old, so the
      # next probe picks the row up again and repairs both.
      @worktree.run!("branch", "-f", @branch_name, probe)
      @worktree.run("branch", "-D", probe)
      save(status: "applied", base_sha: master_sha, on_master: true,
           base_source: "master", content_hash: content_hash,
           master_attempt: applied_attempt(master_sha))
      [ :applied_on_master, @record ]
    end

    def skippable?(content_hash)
      # a lineage row is not CI's: the normal path has to apply it again and
      # own it before anything may push it, so "already applied" does not count
      return false if @record.lineage_only

      !@force && @record.persisted? &&
        @record.status == "applied" && @record.patch_content_hash == content_hash &&
        @record.base_committed_at.present?
    end

    def save_failure(failure_stage:, failure_reason:, content_hash: nil)
      return touch_probe_stamp_only if @master_only

      tolerantly do
        save(status: "failed", failure_stage: failure_stage, failure_reason: failure_reason,
             content_hash: content_hash, keep_base: true)
      end
    end

    def save_empty(result)
      tolerantly do
        save(status: "failed", failure_stage: "empty", failure_reason: clip(result.output),
             keep_base: true)
      end
      [ :empty_patchset, @record ]
    end

    def touch_master_apply_only(attempt)
      tolerantly do
        touch_master_apply(attempt)
        @record.interrupted_attempts = 0
        @record.save!
      end
    end

    # A probe that died before reaching a verdict keeps its status, base
    # metadata, and master verdict columns intact; reload ensures no mutated
    # attributes from a mid-save timeout can leak into the update.
    def touch_probe_stamp_only
      tolerantly do
        @record.reload if @record.persisted?
        @record.assign_attributes(last_master_apply_at: Time.current, interrupted_attempts: 0)
        @record.save!
      end
    end

    def tolerantly
      yield
      nil
    rescue => e
      @save_error = e
    end

    def save(status:, base_sha: nil, on_master: false, base_source: nil,
             failure_stage: nil, failure_reason: nil, conflict_files: [],
             content_hash: nil, master_attempt: :unset, keep_base: false)
      # Compute base metadata before mutating @record so a timeout during
      # commit_time/commit_height/major_for never leaves mutated status/failure
      # columns on @record.
      base_attrs = keep_base ? nil : base_columns(base_sha, on_master, base_source)
      now = Time.current
      @record.assign_attributes(
        topic_id: @message.topic_id,
        branch_name: @branch_name,
        status: status,
        failure_stage: failure_stage,
        failure_reason: failure_reason,
        conflict_files: conflict_files || [],
        patch_content_hash: content_hash,
        attempted_at: now,
        lineage_only: false,
        interrupted_attempts: 0
      )
      @record.assign_attributes(base_attrs) if base_attrs
      touch_master_apply(master_attempt, now: now) unless master_attempt == :unset
      emit_created = @first_real_write || @record.new_record? || @record.lineage_only_was
      @record.save!
      @first_real_write = false
      FeedEvents::Recorder.branch_created(@record) if emit_created
    end

    def base_columns(base_sha, on_master, base_source)
      committed_at = base_sha && @repo.commit_time(base_sha)
      Rails.logger.warn("patch_branches meta lookup failed for #{@branch_name} base #{base_sha}") if base_sha && !committed_at
      { base_sha: base_sha, on_master: on_master, base_source: base_source,
        base_committed_at: committed_at,
        base_commit_height: base_sha && @repo.commit_height(base_sha),
        pg_major: base_sha && @era.major_for(base_sha) }
    end

    def touch_master_apply(attempt, now: Time.current)
      @record.assign_attributes(last_master_apply_at: now, master_apply_sha: attempt[:sha],
                                master_apply_error: attempt[:error],
                                master_conflict_files: attempt[:conflict_files] || [])
    end

    def applied_attempt(master_sha)
      { sha: master_sha, error: nil, conflict_files: [] }
    end

    def failed_attempt(master_sha, result)
      { sha: master_sha, error: clip(result.output), conflict_files: result.conflict_files }
    end

    def clip(text)
      text.to_s.scrub("?").slice(0, 20_000)
    end
  end
end
