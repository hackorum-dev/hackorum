# frozen_string_literal: true

class Admin::ImapSyncStatesController < Admin::BaseController
  def active_admin_section
    :imap_sync
  end

  def index
    @states = ImapSyncState.order(:mailbox_label)
    respond_to do |format|
      format.html do
        @page = params[:page].to_i.clamp(1, 1_000_000)
        @misses = ImapAttempt.unresolved.where(reason: "missed").count
        @failures = ImapAttempt.failures.count
        @records = ImapAttempt.unresolved.order(failed_at: :desc, id: :desc).limit(50).offset((@page - 1) * 50)
      end
      format.json do
        render json: @states.as_json(only: [
          :mailbox_label, :last_uid, :last_checked_at, :last_cycle_started_at,
          :last_cycle_duration_ms, :last_fetched_count, :last_ingested_count,
          :last_duplicate_count, :last_attachment_count,
          :last_backlog_count, :consecutive_error_count, :last_error_class,
          :last_error, :backoff_seconds, :created_at, :updated_at,
          :list_mail_mode, :list_mail_log_since, :list_mail_counts,
          :refused_count, :refused_total, :refused_last_at
        ])
      end
    end
  end
end
