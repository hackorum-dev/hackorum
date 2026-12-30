# frozen_string_literal: true

# In-memory stand-in for Imap::Client. UIDs of a folder only grow, like on a server.
class FakeImap
  attr_reader :selected
  attr_accessor :before_move, :after_move

  def initialize(mailbox: "INBOX", folders: [ "INBOX", "Junk" ])
    @mailbox = mailbox
    @folders = folders.index_with { {} }
    @next_uid = Hash.new(1)
  end

  def deliver(folder, raw)
    uid = @next_uid[folder]
    @next_uid[folder] += 1
    (@folders[folder] ||= {})[uid] = raw
    uid
  end

  def mails(folder) = @folders.fetch(folder, {})
  def receiver = "test"
  def uidvalidity = 1
  def connect! = @selected = @mailbox
  def disconnect! = @selected = nil
  def select_mailbox(name) = @selected = name
  def interrupt_idle! = nil
  def idle_once(timeout:) = :timeout
  def folder?(name) = @folders.key?(name)
  def uids_after(uid) = mails(@selected).keys.select { |u| u > uid }
  def uid_fetch_rfc822(uid) = mails(@selected)[uid]
  def mark_seen(_uid) = true

  def uid_peek(uid, _section = "")
    raw = mails(@selected)[uid]
    raw && { raw: raw, received_at: Time.utc(2026, 1, 2) }
  end

  def folder_status(name)
    folder?(name) ? { count: mails(name).size, total: @next_uid[name] - 1 } : nil
  end

  def move(uid, folder)
    before_move&.call
    raw = mails(@selected).delete(uid)
    deliver(folder, raw) if raw
    after_move&.call
    !raw.nil?
  end
end
