# frozen_string_literal: true

require "net/imap"

class ImapIdleRunner
  DEFAULT_IDLE_TIMEOUT = 1500 # 25 minutes (Gmail drops ~29m, we re-IDLE earlier)
  TRANSIENT_ERRORS = [
    Net::IMAP::Error, IOError, SystemCallError, OpenSSL::SSL::SSLError, Timeout::Error,
    ActiveRecord::RecordNotUnique, ActiveRecord::InvalidForeignKey,
    ActiveRecord::TransactionRollbackError, ActiveRecord::LockWaitTimeout,
    ActiveRecord::ConnectionNotEstablished, ActiveRecord::ConnectionFailed
  ].freeze

  def initialize(label: ENV["IMAP_MAILBOX_LABEL"],
                 client: nil,
                 ingestor: EmailIngestor.new,
                 check: ListMail::Check.from_env,
                 logger: (defined?(Rails) ? Rails.logger : Logger.new($stdout)))
    @label = label
    @client = client || Imap::Client.new(mailbox: label)
    @delivery = Imap::Delivery.new(@client, check, ingestor, logger)
    @check = check
    @logger = logger
    @backoff = 1
    @stop = false
    if @label.nil? || @label.to_s.strip.empty?
      raise ArgumentError, "IMAP_MAILBOX_LABEL is required: use INBOX for a dedicated mail account, or a Gmail label for a shared account"
    end
  end

  # Public: Run the runner with an advisory lock so only one instance is active.
  # Options:
  #   max_cycles: Integer or nil — number of idle cycles to run after initial catch-up (nil = infinite)
  #   idle_timeout: Integer seconds per idle cycle
  def run(max_cycles: nil, idle_timeout: DEFAULT_IDLE_TIMEOUT)
    lock_key = "imap_idle:#{@client.receiver}"
    AdvisoryLock.with_lock(lock_key) do
      begin
        main_loop(max_cycles: max_cycles, idle_timeout: idle_timeout)
      rescue => e
        @logger.error("IMAP runner fatal error: #{e.class}")
        update_state(last_error: e.class.name)
        raise
      end
    end
  end

  private

  def main_loop(max_cycles:, idle_timeout:)
    cycles = 0
    record_mode!
    begin
      connect!
      catch_up!
    rescue *TRANSIENT_ERRORS
      raise if max_cycles == 0
      reconnect_with_backoff
    end
    loop do
      break if @stop
      break if max_cycles && cycles >= max_cycles
      cycles += 1

      begin
        cycle_started = Time.now
        update_state(last_cycle_started_at: cycle_started)

        res = instrument("imap.idle", label: @label, timeout: idle_timeout) do
          @client.idle_once(timeout: idle_timeout) { |_resp| }
        end
        log_info(event: "idle", label: @label, result: res)

        # first, what it moves to the inbox is imported right after
        sync_junk!
        metrics = incremental_sync!
        sync_refused!
        duration_ms = ((Time.now - cycle_started) * 1000).to_i
        update_state({
          last_cycle_duration_ms: duration_ms,
          last_fetched_count: metrics[:fetched_count],
          last_ingested_count: metrics[:ingested_count],
          last_duplicate_count: metrics[:duplicate_count],
          last_attachment_count: metrics[:attachments_count],
          last_backlog_count: metrics[:backlog_count],
          consecutive_error_count: 0,
          backoff_seconds: 0
        })
        instrument("imap.incremental_sync", label: @label, **metrics.merge(duration_ms: duration_ms)) { nil }
        @backoff = 1
      rescue => e
        log_warn(event: "error", where: "idle_or_sync", error_class: e.class.to_s, backoff: @backoff)
        update_state(last_error: e.class.name, last_error_class: e.class.to_s, consecutive_error_count: state.consecutive_error_count.to_i + 1, backoff_seconds: @backoff)
        break if @stop
        reconnect_with_backoff
      ensure
        update_state(last_checked_at: Time.now)
      end
    end
  ensure
    close_watchdog
    disconnect!
  end

  def connect!
    @client.connect!
    bind_source(@label)
  rescue Imap::Client::MissingMailbox
    retire(@label)
    raise
  end

  def disconnect!
    @client.disconnect!
  rescue StandardError
  end

  def reconnect_with_backoff
    loop do
      sleep [ @backoff, 60 ].min
      @backoff = [ @backoff * 2, 60 ].min
      begin
        disconnect!
        state.reload
        connect!
        catch_up!
        return
      rescue => e
        log_warn(event: "reconnect_failed", error_class: e.class.to_s, backoff: @backoff)
        return if @stop
      end
    end
  end

  def state
    @state ||= ImapSyncState.for_label(@label)
  end

  def update_state(attrs)
    state.update_columns(attrs) # avoid validations, just store diagnostics
  end

  def catch_up!
    sync_refused!
    sync_junk!
    loop do
      metrics = incremental_sync!
      break if metrics[:fetched_count].to_i == 0
    end
    sync_refused!
  end

  def record_mode!
    log_warn(event: "no_list_mark_key", message: "LIST_MARK_KEY is not set, no mail counts as delivered by a list") unless @check.key?
    return if state.list_mail_mode == @check.mode

    # a new mode looks at all of Junk again
    attrs = { list_mail_mode: @check.mode, list_mail_log_since: nil, junk_last_uid: 0 }
    attrs.merge!(list_mail_log_since: Time.current, list_mail_counts: {}) unless @check.enforce?
    ImapAttempt.transaction do
      attempts.unfinished.where(folder: ListMail::JUNK).update_all(reason: "mode_change", failed_at: Time.current)
      update_state(attrs)
    end
  end

  def sync_refused!
    status = @client.folder_status(ListMail::REFUSED) || { count: 0, total: 0 }
    attrs = { refused_count: status[:count], refused_total: status[:total] }
    attrs[:refused_last_at] = Time.current if state.refused_total && status[:total] > state.refused_total
    update_state(attrs)
  end

  def sync_junk!
    if @client.folder?(ListMail::JUNK)
      # A retry can move the mail and clear its record after we discover the UID.
      # Binding also retires unfinished attempts from other inbox labels.
      skipped = ImapAttempt.where(receiver: @client.receiver, folder: ListMail::JUNK)
        .where.not(failed_at: nil, imap_sync_state_id: state.id).pluck(:uidvalidity, :uid).to_set
      @client.select_mailbox(ListMail::JUNK)
      bind_folder(ListMail::JUNK)
      validity = @client.uidvalidity
      while (uids = @client.uids_after(state.junk_last_uid)).present?
        uids.sort.each do |uid|
          if skipped.include?([ validity, uid ])
            checkpoint(uid)
          else
            process_uid(uid)
          end
        end
      end
      begin
        @client.select_mailbox(@label)
      rescue Imap::Client::MissingMailbox
        retire(@label)
        raise
      end
    else
      retire(ListMail::JUNK)
    end
    bind_folder(@label)
  end

  def attempts
    ImapAttempt.where(imap_sync_state_id: state.id)
  end

  def retire(folder)
    cursor = folder == ListMail::JUNK ? :junk_last_uid : :last_uid
    ImapAttempt.transaction do
      retire_other_junk if folder == ListMail::JUNK
      attempts.unfinished.where(folder: folder).update_all(reason: "changed", failed_at: Time.current)
      update_state(cursor => 0, sources: state.sources.except(folder))
    end
  end

  def retire_other_junk
    ImapAttempt.unfinished.where(receiver: @client.receiver, folder: ListMail::JUNK)
      .where.not(imap_sync_state_id: state.id).update_all(reason: "changed", failed_at: Time.current)
  end

  def bind_source(folder)
    source = [ @client.receiver, @client.uidvalidity ]
    previous = state.sources[folder]
    if previous != source
      ImapAttempt.transaction do
        retire(folder) if previous
        update_state(sources: state.sources.merge(folder => source))
      end
    end
    source
  end

  def bind_folder(folder)
    @cursor = folder == ListMail::JUNK ? :junk_last_uid : :last_uid
    source = bind_source(folder)
    retire_other_junk if folder == ListMail::JUNK
    @source = ImapAttempt.where(folder: folder, receiver: source.first, uidvalidity: source.last)
    @source.unfinished.order(:uid).pluck(:uid).each { |uid| process_uid(uid) }
  end

  def incremental_sync!
    uids = @client.uids_after(state.last_uid).sort
    ingested = attachments = 0
    uids.each do |uid|
      result = process_uid(uid)
      next unless result&.message
      ingested += 1
      attachments += result.message.attachments.count
    end
    { fetched_count: uids.size, ingested_count: ingested, duplicate_count: uids.size - ingested,
      attachments_count: attachments, backlog_count: uids.size }
  end

  def checkpoint(uid, counter = nil)
    attrs = { @cursor => uid }
    if counter
      attrs[:list_mail_counts] = state.list_mail_counts.merge(counter => state.list_mail_counts[counter].to_i + 1)
    end
    if @cursor == :last_uid
      state.update!(**attrs, last_checked_at: Time.current, last_error: nil)
    else
      update_state(attrs)
    end
  end

  def process_uid(uid)
    @source.new(uid: uid).synchronize { process_locked(uid) }
  end

  def process_locked(uid)
    record = @source.find_or_initialize_by(uid: uid)
    if record.failed_at
      checkpoint(uid)
      return
    end
    return fail_uid(record, "interrupted") if record.attempts >= 3

    record.update!(imap_sync_state: state, attempts: record.attempts + 1, stage: "fetch")
    deliver(record, automatic: true)
  rescue *TRANSIENT_ERRORS
    raise
  rescue Imap::Delivery::Missing
    fail_uid(record, "missing")
  rescue StandardError => e
    if e.is_a?(ActiveRecord::RecordInvalid) && e.record.is_a?(Alias) && e.record.errors.of_kind?(:name, :taken)
      raise ActiveRecord::RecordNotUnique
    end
    raise unless record&.persisted?
    fail_uid(record, e.class.name)
  end

  def fail_uid(record, reason)
    ImapAttempt.transaction do
      record.reload.fail!(reason)
      checkpoint(record.uid)
    end
    nil
  end

  def deliver(record, automatic:)
    watch do
      result = @delivery.process(record) do |outcome|
        checkpoint(record.uid, outcome.counter) if automatic
        if outcome.action == :check_failed
          record.fail!("check_failed")
        elsif outcome.action == :missed
          record.expected_list_id = outcome.expected.id
          record.fail!("missed")
        else
          record.destroy!
        end
        outcome
      end
      mark_seen(record.uid) if result.message
      result
    end
  end

  def mark_seen(uid)
    @client.mark_seen(uid)
  rescue StandardError
    log_warn(event: "mark_seen_failed", uid: uid)
  end

  def close_watchdog
    @watchdog&.close
    @watchdog = nil
  end

  def watch
    @watchdog ||= IO.popen([ { "RUBYOPT" => nil }, RbConfig.ruby, "--disable-gems",
                            Rails.root.join("script/imap_watchdog.rb").to_s, Process.pid.to_s ], "w")
    @watchdog.sync = true
    @watchdog.write("+")
    begin
      yield
    ensure
      @watchdog.write("-")
    end
  rescue Errno::EPIPE
    close_watchdog
    raise
  end

  public

  def retry_mail(id)
    attempt = ImapAttempt.unresolved.find_by(id: id)
    return :done unless attempt

    attempt.synchronize do
      record = ImapAttempt.unresolved.find_by(id: id)
      next :done unless record
      next :changed unless record.receiver == @client.receiver && (record.folder == ListMail::JUNK || record.folder == @label)

      begin
        @client.connect!
        @client.select_mailbox(record.folder) unless record.folder == @label
        next :changed unless record.uidvalidity == @client.uidvalidity

        record.update!(imap_sync_state: state, attempts: record.attempts + 1, stage: "fetch", reason: "interrupted", failed_at: Time.current)
        result = deliver(record, automatic: false)
        result.action == :check_failed ? :failed : result.action
      rescue StandardError => e
        next :done if record.destroyed?
        record.reload.fail!(e.class.name)
        :failed
      end
    end
  ensure
    close_watchdog
    disconnect!
  end

  def stop!
    @stop = true
    @client&.interrupt_idle!
  end

  def respond_to_logger_info?
    @logger && @logger.respond_to?(:info)
  end
  def respond_to_logger_warn?
    @logger && @logger.respond_to?(:warn)
  end

  def log_info(payload)
    @logger.info(payload) if respond_to_logger_info?
  end
  def log_warn(payload)
    @logger.warn(payload) if respond_to_logger_warn?
  end

  def instrument(name, **payload)
    if defined?(ActiveSupport::Notifications)
      ActiveSupport::Notifications.instrument(name, payload) { yield }
    else
      yield
    end
  end
end
