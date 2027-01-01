require "fileutils"

module Hackorum
  module Metrics
    def self.enabled? = ENV["METRICS_ENABLED"].to_s == "1"
  end
end

if Hackorum::Metrics.enabled?
  require "prometheus/client"
  require "prometheus/client/data_stores/direct_file_store"
  require "yabeda/rails"
  require "yabeda/prometheus"

  # multi-process puma: every worker writes its own file, the exporter sums them
  # (config/puma.rb wipes the dir on boot)
  store_dir = Rails.root.join("tmp", "prometheus")
  FileUtils.mkdir_p(store_dir)
  Prometheus::Client.config.data_store =
    Prometheus::Client::DataStores::DirectFileStore.new(dir: store_dir.to_s)

  # late require: the yabeda-rails railtie initializer does not run
  Yabeda::Rails.install!
  Rails.application.config.after_initialize do
    Yabeda.configure! unless Yabeda.already_configured?
  end

  # Read active cases on each scrape. A per-process gauge would keep old labels after acknowledgement.
  class Hackorum::Metrics::PendingReplies
    def name = :hackorum_pending_reply
    def type = :gauge
    def docstring = "Unconfirmed delivery or overdue pending reply"

    def values
      MailEchoReport.alert_ids.to_h { |id| [ { message_id: id }, 1 ] }
    rescue ActiveRecord::StatementInvalid, ActiveRecord::ConnectionNotEstablished => e
      Rails.logger.warn("[metrics] pending replies unavailable: #{e.class}")
      {}
    end
  end

  Yabeda::Prometheus.registry.register(Hackorum::Metrics::PendingReplies.new)

  Yabeda.configure do
    group :hackorum do
      gauge :solid_queue_ready_jobs,     comment: "Jobs waiting in ready executions", aggregation: :most_recent
      gauge :solid_queue_scheduled_jobs, comment: "Jobs scheduled for later", aggregation: :most_recent
      gauge :solid_queue_failed_jobs,    comment: "Jobs in failed executions", aggregation: :most_recent
      gauge :solid_queue_oldest_ready_seconds, comment: "Age of the oldest ready job", aggregation: :most_recent
      gauge :imap_last_ingest_timestamp_seconds, comment: "Last IMAP message processed (unix time, 0 = none)", aggregation: :most_recent
      gauge :imap_failures, comment: "Outstanding IMAP failures", aggregation: :most_recent
      gauge :imap_failure_timestamp_seconds, comment: "Newest outstanding IMAP failure", aggregation: :most_recent
      gauge :list_mail_refused_messages, comment: "Mail the IMAP worker refused, all time", tags: %i[mailbox], aggregation: :most_recent
      gauge :list_mail_log_start_timestamp_seconds, comment: "Start of the log mode of the list mail check (unix time, 0 = enforce)", aggregation: :most_recent
      counter :bot_guard_requests_total, comment: "Requests seen by the bot guard", tags: %i[tier]
      counter :bot_guard_shed_total,     comment: "Requests shed by the bot guard", tags: %i[reason tier]
      counter :bot_guard_flags_total,    comment: "UAs flagged by clustering"
      counter :bot_guard_verifications_total, comment: "Browser proof verifications", tags: %i[result]
      counter :csp_reports_total,        comment: "CSP violation reports received", tags: %i[directive disposition]
    end

    collect do
      if SolidQueue::Job.table_exists?
        hackorum.solid_queue_ready_jobs.set({}, SolidQueue::ReadyExecution.count)
        hackorum.solid_queue_scheduled_jobs.set({}, SolidQueue::ScheduledExecution.count)
        hackorum.solid_queue_failed_jobs.set({}, SolidQueue::FailedExecution.count)
        oldest = SolidQueue::ReadyExecution.minimum(:created_at)
        hackorum.solid_queue_oldest_ready_seconds.set({}, oldest ? (Time.current - oldest).to_i : 0)
      else
        hackorum.solid_queue_ready_jobs.set({}, 0)
        hackorum.solid_queue_scheduled_jobs.set({}, 0)
        hackorum.solid_queue_failed_jobs.set({}, 0)
        hackorum.solid_queue_oldest_ready_seconds.set({}, 0)
      end
    rescue ActiveRecord::StatementInvalid, ActiveRecord::ConnectionNotEstablished => e
      Rails.logger.warn("[metrics] solid queue collect failed: #{e.class}: #{e.message}")
    end

    # primary db, separate from the queue db above
    collect do
      hackorum.imap_failures.set({}, ImapAttempt.failures.count)
      hackorum.imap_failure_timestamp_seconds.set({}, ImapAttempt.failures.maximum(:failed_at).to_f)
      hackorum.imap_last_ingest_timestamp_seconds.set({}, ImapSyncState.maximum(:updated_at).to_i)
      # without a label it would start at 0, and the first real value would read as growth
      ImapSyncState.where.not(refused_total: nil).pluck(:mailbox_label, :refused_total).each do |mailbox, total|
        hackorum.list_mail_refused_messages.set({ mailbox: mailbox }, total)
      end
      hackorum.list_mail_log_start_timestamp_seconds.set({}, ImapSyncState.minimum(:list_mail_log_since).to_i)
    rescue ActiveRecord::StatementInvalid, ActiveRecord::ConnectionNotEstablished => e
      Rails.logger.warn("[metrics] imap collect failed: #{e.class}: #{e.message}")
    end
  end
end
