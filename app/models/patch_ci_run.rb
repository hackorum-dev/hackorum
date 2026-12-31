class PatchCiRun < ApplicationRecord
  STATUSES = %w[
    ci_none pushed_awaiting_ci push_failed queued running success
    build_failed build_timeout tests_failed tests_timeout
    cancelled infra_error
  ].freeze

  TERMINAL_STATUSES = %w[
    success build_failed build_timeout tests_failed tests_timeout
    cancelled infra_error
  ].freeze

  # a branch whose CI is still out there somewhere: pushed but unclaimed, or
  # running. Force-pushing one burns the slot, so every consumer needs the
  # same list - dashboards, the rebase tier, the stuck marker
  IN_FLIGHT_BRANCH_STATUSES = %w[pushed_awaiting_ci queued running].freeze

  belongs_to :patch_branch

  validates :github_run_id, presence: true
  validates :status, inclusion: { in: STATUSES }

  after_save :store_payload_stats, if: -> { saved_change_to_id? || saved_change_to_payload? }

  scope :terminal, -> { where(status: TERMINAL_STATUSES) }

  # [github_run_id, run_attempt] of the runs whose verdict is stored together
  # with their payload and can never change: promote only fires on a matching
  # pushed_head_sha, and that sha only moves on a new push, which means a new
  # run id. ingest_error rows stay out: their payload never made it into the
  # row, so a re-read is still worth something.
  def self.settled_keys(run_ids)
    terminal.where.not(payload: nil)
            # qualified: the self-join below carries the column twice
            .where("NOT (patch_ci_runs.payload ? 'ingest_error')" \
                   " OR patch_ci_runs.payload ->> 'terminal_ingest_error' = 'true'")
            # a stored verdict the branch never took is the self-healing path
            # for a push interrupted between git push and the row update: the
            # re-push is deterministic, so the same sha produces no new github
            # run, and only a re-ingest can promote the verdict already there.
            # matched on the promoted run's sha, not its id: a re-run gives one
            # sha two run ids, the branch can only promote one of them, and the
            # other would else be re-read every cycle forever
            .joins(:patch_branch)
            .joins("LEFT JOIN patch_ci_runs promoted ON promoted.id = patch_branches.latest_ci_run_id")
            .where("promoted.head_sha IS NOT DISTINCT FROM patch_ci_runs.head_sha" \
                   " OR patch_branches.pushed_head_sha IS DISTINCT FROM patch_ci_runs.head_sha")
            .where(github_run_id: run_ids)
            .pluck(:github_run_id, :run_attempt).to_set
  end

  # payload is up to 256KB of github json per row - never haul it into a list.
  # Lazy, not a constant: column_names queries, and a class body that needs the
  # database cannot be eager-loaded with the database down - which is exactly
  # when you want a console.
  def self.list_columns
    @list_columns ||= (column_names - %w[payload]).map(&:to_sym).freeze
  end

  # Use the stored jsonb text for both ingest and backfill. NULL has_ingest_error
  # marks an old row, including when both counts legitimately stay NULL.
  PAYLOAD_STATS = <<~SQL.freeze
    ccache_hit = CASE WHEN payload #>> '{ccache,hit}' ~ '^[0-9]{1,15}$'
                      THEN (payload #>> '{ccache,hit}')::bigint END,
    ccache_miss = CASE WHEN payload #>> '{ccache,miss}' ~ '^[0-9]{1,15}$'
                       THEN (payload #>> '{ccache,miss}')::bigint END,
    build_ok = COALESCE(payload -> 'build' ->> 'ok' = 'true', false),
    has_ingest_error = payload ->> 'ingest_error' IS NOT NULL
  SQL

  def self.backfill_payload_stats
    where(has_ingest_error: nil).in_batches(order: :desc).update_all(PAYLOAD_STATS)
  end

  def terminal?
    TERMINAL_STATUSES.include?(status)
  end

  private

  def store_payload_stats
    self.class.where(id: id).update_all(PAYLOAD_STATS)
  end
end
