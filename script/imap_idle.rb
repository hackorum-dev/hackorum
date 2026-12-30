#!/usr/bin/env ruby
# frozen_string_literal: true

#
# IMAP IDLE runner for continuous Gmail ingestion
#
# Description
# - Long-lived process that connects to Gmail IMAP, performs an initial catch-up,
#   then waits using IDLE for new messages. New UIDs are fetched, ingested via
#   EmailIngestor, and marked as seen after successful DB commit. Sync metrics
#   are stored in ImapSyncState and visible at /admin/imap_sync_states (HTML/JSON).
#
# Required environment
# - IMAP_USERNAME: Gmail username (email)
# - IMAP_PASSWORD: Gmail App Password (with 2FA enabled)
# - IMAP_MAILBOX_LABEL: mailbox to read (INBOX for a dedicated account, or a Gmail label for a shared account)
#
# - LIST_MAIL_CHECK: log (import everything, count what has no list mark) or enforce (refuse it, needs LIST_MARK_KEY)
#
# Optional environment
# - LIST_MARK_KEY, LIST_MARK_KEY_PREVIOUS: key of the list mark that rspamd adds
# - IMAP_HOST (default: imap.gmail.com)
# - IMAP_PORT (default: 993)
# - IMAP_SSL  (default: true)

# Run (examples)
# - Script:      IMAP_USERNAME=... IMAP_PASSWORD=... IMAP_MAILBOX_LABEL=... ruby script/imap_idle.rb
#
# Stop / shutdown
# - Send SIGTERM or SIGINT (Ctrl+C). The runner exits the IDLE loop and disconnects cleanly.
#
# Notes
# - Use a dedicated Gmail account subscribed to the mailing list.
# - Prefer App Passwords over main credentials; rotate periodically.
# - One process per mailbox label/account.

require_relative "../config/environment"
require_relative "../app/services/imap_idle_runner"

logger = defined?(Rails) ? Rails.logger : Logger.new($stdout)
label = ENV['IMAP_MAILBOX_LABEL']
if label.nil? || label.strip.empty?
  STDERR.puts 'ERROR: IMAP_MAILBOX_LABEL must be set: use INBOX for a dedicated mail account, or a Gmail label for a shared account.'
  exit 1
end

runner = ImapIdleRunner.new(label: label, logger: logger)

stop_r, stop_w = IO.pipe
Signal.trap('TERM') { stop_w.write_nonblock("\0") rescue nil }
Signal.trap('INT')  { stop_w.write_nonblock("\0") rescue nil }

Thread.new do
  IO.select([ stop_r ])
  stop_r.close
  logger.info('[imap_idle] Signal received, stopping...') if logger
  runner.stop!
end

logger.info("[imap_idle] Starting IMAP IDLE runner for #{label}") if logger

begin
  runner.run
rescue SystemExit, Interrupt
  # normal exit
rescue StandardError, SystemStackError => e
  logger.error("[imap_idle] Fatal error: #{e.class}") if logger
  exit 1
ensure
  stop_w.close rescue nil
  logger.info('[imap_idle] Exiting') if logger
end
