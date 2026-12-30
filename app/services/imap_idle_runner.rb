# frozen_string_literal: true

require "net/imap"

class ImapIdleRunner
  DEFAULT_IDLE_TIMEOUT = 1500 # 25 minutes (Gmail drops ~29m, we re-IDLE earlier)
  TRANSIENT_ERRORS = [
    Net::IMAP::Error, IOError, SystemCallError, OpenSSL::SSL::SSLError, Timeout::Error,
    ActiveRecord::ConnectionNotEstablished, ActiveRecord::ConnectionFailed
  ].freeze

  def initialize(label: ENV["IMAP_MAILBOX_LABEL"],
                 client: nil,
                 ingestor: EmailIngestor.new,
                 check: ListMail::Check.from_env,
                 logger: (defined?(Rails) ? Rails.logger : Logger.new($stdout)))
    @label = label
    @client = client || Imap::Client.new(mailbox: label)
    @ingestor = ingestor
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
    lock_key = "imap_idle:#{@label}"
    AdvisoryLock.with_lock(lock_key) do
      begin
        main_loop(max_cycles: max_cycles, idle_timeout: idle_timeout)
      rescue => e
        @logger.error("IMAP runner fatal error: #{e.class}: #{e.message}\n#{e.backtrace&.first(10)&.join("\n")}")
        update_state(last_error: short_error(e))
        raise
      end
    end
  end

  private

  def main_loop(max_cycles:, idle_timeout:)
    cycles = 0
    record_mode!
    connect!
    catch_up!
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
        log_warn(event: "error", where: "idle_or_sync", error_class: e.class.to_s, message: e.message, backoff: @backoff)
        update_state(last_error: short_error(e), last_error_class: e.class.to_s, consecutive_error_count: state.consecutive_error_count.to_i + 1, backoff_seconds: @backoff)
        break if @stop
        reconnect_with_backoff
      ensure
        update_state(last_checked_at: Time.now)
      end
    end
  ensure
    disconnect!
  end

  def connect!
    @client.connect!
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
        connect!
        return
      rescue => e
        log_warn(event: "reconnect_failed", error_class: e.class.to_s, message: e.message, backoff: @backoff)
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
    update_state(attrs)
  end

  def sync_refused!
    status = @client.folder_status(ListMail::REFUSED) || { count: 0, total: 0 }
    attrs = { refused_count: status[:count], refused_total: status[:total] }
    attrs[:refused_last_at] = Time.current if state.refused_total && status[:total] > state.refused_total
    update_state(attrs)
  end

  def sync_junk!
    return unless @client.folder?(ListMail::JUNK)

    @client.select_mailbox(ListMail::JUNK)
    while (uids = @client.uids_after(state.junk_last_uid)).present?
      uids.each { |uid| process_junk_uid(uid) }
    end
    @client.select_mailbox(@label)
  end

  def process_junk_uid(uid)
    raw = @client.uid_peek(uid, "HEADER")&.fetch(:raw)
    verdict = @check.junk(ListMail::IncomingMail.new(raw)) if raw
    counter = nil
    if verdict && @check.enforce?
      log_verdict("junk", uid, verdict) unless verdict.action == :skip
      @client.move(uid, @label) if verdict.action == :move
      @client.move(uid, ListMail::REFUSED) if verdict.action == :refuse
    elsif verdict && verdict.lists.any?
      log_verdict("junk", uid, verdict)
      counter = verdict.action == :move ? "junk_marked" : "junk_unmarked"
    end
    # not update!, updated_at stands for the inbox
    update_state(junk_last_uid: uid, **count(counter))
  rescue *TRANSIENT_ERRORS
    raise
  rescue => e
    log_error(event: "junk_error", uid: uid, error_class: e.class.to_s, message: e.message)
    update_state(junk_last_uid: uid, last_error: short_error(e))
  end

  def count(counter)
    return {} unless counter

    { list_mail_counts: state.list_mail_counts.merge(counter => state.list_mail_counts[counter].to_i + 1) }
  end

  def log_verdict(event, uid, verdict, incoming = nil)
    log_warn({ event: event, mode: @check.mode, uid: uid, action: verdict.action, reason: verdict.reason,
               lists: verdict.lists.map(&:identifier), message_id: incoming&.message_id,
               envelope_sender: incoming&.envelope_sender }.compact)
  end

  def incremental_sync!
    uids = instrument("imap.search", label: @label, last_uid: state.last_uid.to_i) do
      @client.uids_after(state.last_uid.to_i)
    end
    fetched = uids&.size || 0
    return { fetched_count: 0, ingested_count: 0, duplicate_count: 0, attachments_count: 0, backlog_count: 0 } if fetched == 0

    ingested = 0
    duplicates = 0
    attachments = 0

    uids.sort.each do |uid|
      result = process_uid(uid)
      if result[:ingested]
        ingested += 1
        attachments += result[:attachments]
      else
        duplicates += 1
      end
    end

    { fetched_count: fetched, ingested_count: ingested, duplicate_count: duplicates, attachments_count: attachments, backlog_count: fetched }
  end

  def process_uid(uid)
    raw = instrument("imap.fetch", label: @label, uid: uid) do
      @client.uid_fetch_rfc822(uid)
    end
    unless raw
      state.update!(last_uid: uid, last_checked_at: Time.now)
      return { ingested: false, attachments: 0 }
    end

    incoming = ListMail::IncomingMail.new(raw)
    @check.enforce? ? enforce(uid, incoming) : log_only(uid, incoming)
  rescue *TRANSIENT_ERRORS
    # connection trouble: retry this uid after reconnect instead of skipping it
    raise
  rescue => e
    log_error(event: "ingest_error", uid: uid, error_class: e.class.to_s, message: e.message)
    state.update!(last_uid: uid, last_checked_at: Time.now, last_error: short_error(e))
    { ingested: false, attachments: 0 }
  end

  def enforce(uid, incoming)
    verdict = @check.inbox(incoming)
    case verdict.action
    when :import
      import(uid, incoming, verdict.lists, trusted_author: verdict.trusted_author)
    when :refuse
      log_verdict("refused", uid, verdict, incoming)
      @client.move(uid, ListMail::REFUSED)
      skip(uid)
    else
      log_verdict("not_imported", uid, verdict, incoming)
      skip(uid)
    end
  end

  # imports by To and Cc without a check, only counts what enforce would do
  def log_only(uid, incoming)
    lists = incoming.addressed_lists
    verdict, counter = trial(uid, incoming, lists)
    log_verdict("list_mail_trial", uid, verdict, incoming) if counter
    if lists.empty?
      log_warn(event: "no_list_match", uid: uid, message_id: incoming.message_id,
               to: Array(incoming.mail.to).join(", "), cc: Array(incoming.mail.cc).join(", "),
               subject: incoming.mail.subject, message: "Could not resolve mailing list from To/CC headers")
      return skip(uid, counter: counter)
    end

    import(uid, incoming, lists, trusted_author: true, counter: counter)
  end

  def trial(uid, incoming, lists)
    verdict = @check.inbox(incoming)
    counter =
      if verdict.action == :refuse then "refused"
      elsif verdict.reason == "archived_delivery" then "archived_unmarked"
      elsif verdict.action == :import && lists.empty? then "marked_not_imported"
      elsif verdict.action == :import && !verdict.trusted_author then "untrusted_author"
      end
    [ verdict, counter ]
  rescue *TRANSIENT_ERRORS
    raise
  rescue => e
    log_error(event: "list_mail_trial_error", uid: uid, error_class: e.class.to_s, message: e.message)
    [ nil, nil ]
  end

  def skip(uid, counter: nil)
    state.update!(last_uid: uid, last_checked_at: Time.now, **count(counter))
    { ingested: false, attachments: 0 }
  end

  def import(uid, incoming, mailing_lists, trusted_author:, counter: nil)
    msg = nil
    ActiveRecord::Base.transaction do
      msg = instrument("ingestor.ingest", uid: uid) do
        @ingestor.ingest_raw(incoming.raw, mailing_list: mailing_lists.first, trust_date: true, trusted_author: trusted_author)
      end
      mailing_lists.drop(1).each do |ml|
        MessageMailingList.find_or_create_by!(message: msg, mailing_list: ml) if msg
      end
    end

    @client.mark_seen(uid)
    state.update!(last_uid: uid, last_checked_at: Time.now, last_error: nil, **count(counter))
    log_info(event: "ingest", uid: uid, message_id: msg&.message_id, duplicate: msg.nil?, trusted_author: trusted_author,
             attachments: (msg ? msg.attachments.count : 0))
    { ingested: !msg.nil?, attachments: (msg ? msg.attachments.count : 0) }
  end

  def short_error(e)
    msg = e.message.to_s
    msg.length > 500 ? msg[0, 500] + "…" : msg
  end

  public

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
  def respond_to_logger_error?
    @logger && @logger.respond_to?(:error)
  end

  def log_info(payload)
    @logger.info(payload) if respond_to_logger_info?
  end
  def log_warn(payload)
    @logger.warn(payload) if respond_to_logger_warn?
  end
  def log_error(payload)
    @logger.error(payload) if respond_to_logger_error?
  end

  def instrument(name, **payload)
    if defined?(ActiveSupport::Notifications)
      ActiveSupport::Notifications.instrument(name, payload) { yield }
    else
      yield
    end
  end
end
