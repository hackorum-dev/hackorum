# frozen_string_literal: true

require "net/imap"

module Imap
  # Thin wrapper around Net::IMAP (Gmail or any IMAP server).
  # Provides connect/login/select, UID search/fetch, IDLE, and mark-seen helpers.
  class Client
    class MissingMailbox < IOError; end

    DEFAULT_HOST = "imap.gmail.com"
    DEFAULT_PORT = 993

    attr_reader :host, :port, :ssl, :username, :password, :mailbox

    def initialize(host: ENV["IMAP_HOST"] || DEFAULT_HOST,
                   port: (ENV["IMAP_PORT"] || DEFAULT_PORT).to_i,
                   ssl:  ENV.key?("IMAP_SSL") ? truthy?(ENV["IMAP_SSL"]) : true,
                   username: ENV["IMAP_USERNAME"],
                   password: ENV["IMAP_PASSWORD"],
                   mailbox:  ENV["IMAP_MAILBOX_LABEL"])
      @host = host
      @port = port
      @ssl = ssl
      @username = username
      @password = password
      @mailbox = mailbox
      @imap = nil
      @selected = nil
      if @mailbox.nil? || @mailbox.to_s.strip.empty?
        raise ArgumentError, "IMAP_MAILBOX_LABEL is required: use INBOX for a dedicated mail account, or a Gmail label for a shared account"
      end
    end

    def connect!(read_only: false)
      disconnect!
      @imap = Net::IMAP.new(@host, port: @port, ssl: @ssl)
      @imap.login(@username, @password) if @username && @password
      if read_only
        @imap.examine(@mailbox)
        @selected = @mailbox
      else
        select_mailbox(@mailbox)
      end
      self
    end

    def each_message_id
      ensure_imap!
      count = @imap.responses("EXISTS").last
      uids = @imap.uid_search([ "ALL" ]).to_a.uniq
      raise IOError unless count == uids.size

      section = "HEADER.FIELDS (MESSAGE-ID)"
      uids.each_slice(200) do |batch|
        headers = {}
        @imap.uid_fetch(batch, "BODY.PEEK[#{section}]").each do |data|
          header = data.attr.find { |name, _| name.casecmp?("BODY[#{section}]") }&.last
          headers[data.attr["UID"]] = header if header
        end
        batch.each { |uid| yield uid, headers.fetch(uid) }
      end
    end

    def disconnect!
      return unless @imap
      begin
        @imap.logout
      rescue StandardError
        # ignore
      ensure
        begin
          @imap.disconnect
        rescue StandardError
        end
      end
      @imap = nil
      @selected = nil
    end

    def receiver = [ host, port, username ].to_json

    def uidvalidity
      @imap.responses("UIDVALIDITY").last || raise(IOError, "missing UIDVALIDITY")
    end

    def connected?
      !@imap.nil?
    end

    def select_mailbox(box)
      ensure_imap!
      @imap.select(box)
      @selected = box
      box
    rescue Net::IMAP::NoResponseError
      raise MissingMailbox if box == mailbox && !folder?(box)
      raise
    end

    def selected_mailbox
      @selected
    end

    def uid_fetch_rfc822(uid)
      ensure_imap!
      data = @imap.uid_fetch(uid, "BODY.PEEK[]")
      Array(data).find { |item| item.attr["UID"] == uid && item.attr["BODY[]"] }&.attr&.fetch("BODY[]")
    end

  # does not set \Seen
  def uid_peek(uid, section = "")
    ensure_imap!
    data = @imap.uid_fetch(uid, [ "BODY.PEEK[#{section}]", "INTERNALDATE" ])
    attrs = Array(data).find { |item| item.attr["UID"] == uid && item.attr["BODY[#{section}]"] }&.attr
    return nil unless attrs
    { raw: attrs["BODY[#{section}]"], received_at: Net::IMAP.decode_datetime(attrs["INTERNALDATE"]) }
  end

  def folder?(name)
    ensure_imap!
    @imap.list("", name).present?
  end

  # total: every mail that ever was in the folder. nil without the folder.
  def folder_status(name)
    return unless folder?(name)
    status = @imap.status(name, %w[MESSAGES UIDNEXT])
    { count: status["MESSAGES"], total: status["UIDNEXT"] - 1 }
  end

  # MOVE is one step on the server, a mail is never in both folders or in none
  def move(uid, folder)
    ensure_imap!
    @imap.create(folder) unless folder?(folder)
    @imap.clear_responses("COPYUID")
    response = @imap.uid_move(uid, folder)
    copies = @imap.clear_responses("COPYUID")
    code = response.data.code
    return true if code&.name == "COPYUID" && code.data.source_uids.include?(uid)
    copies.any? { |copy| copy.source_uids.include?(uid) }
  end

  def mark_seen(uid)
    ensure_imap!
    @imap.uid_store(uid, "+FLAGS.SILENT", [ :Seen ])
    true
  end

  # Returns a sorted list of UIDs greater than the given UID, limited to a batch size.
  # Uses UID FETCH to avoid SEARCH parsing quirks and to keep requests bounded.
  def uids_after(uid, batch_size: (ENV["IMAP_BATCH_SIZE"] || 200).to_i)
    ensure_imap!
    start = uid.to_i + 1
    last = max_uid
    return [] if last.nil? || last < start
    # gaps of batch_size or more (expunged or relabelled mail) must not
    # look like the end of the mailbox
    loop do
      finish = [ last, start + batch_size - 1 ].min
      data = @imap.uid_fetch("#{start}:#{finish}", [ "UID" ])
      uids = Array(data).filter_map { |d| d.attr["UID"] }.select { |id| id.between?(start, finish) }.uniq.sort
      return uids if uids.any? || finish >= last
      start = finish + 1
    end
  end

  # Returns the highest UID in the selected mailbox/label, or 0 if empty
  def max_uid
    ensure_imap!
    data = @imap.uid_fetch("*", [ "UID" ])
    return 0 if data.nil? || data.empty?
    data.filter_map { |item| item.attr["UID"] }.max || 0
  end

    # Performs a single IDLE cycle up to timeout seconds.
    # Returns :activity if any notification arrived, :timeout if none.
    # If a block is given, yields each response as it arrives.
    def idle_once(timeout: 1500)
      ensure_imap!
      got_activity = false
      begin
        if @imap.respond_to?(:idle)
          # Break IDLE promptly on first response so the caller can FETCH.
          # idle_done must be called from a separate thread: the response
          # handler runs inside the receiver thread's monitor lock, so a
          # direct call would deadlock or extend the lock window and race
          # with signal-driven shutdown. rescue nil handles the case where
          # the connection is torn down before the thread runs.
          idle_done_called = false
          @imap.idle(timeout) do |resp|
            next unless resp.is_a?(Net::IMAP::UntaggedResponse)
            got_activity = true
            yield resp if block_given?
            unless idle_done_called
              idle_done_called = true
              Thread.new { @imap.idle_done rescue nil }
            end
          end
        else
          # Fallback: manual IDLE
          @imap.send_command("IDLE")
          start_time = Time.now
          while (Time.now - start_time) < timeout
            resp = @imap.get_response
            if resp
              got_activity = true
              yield resp if block_given?
              @imap.idle_done
              break
            else
              sleep 0.5
            end
          end
          # If we timed out without activity, end IDLE cleanly
          @imap.idle_done unless got_activity
        end
      rescue Net::IMAP::Error, IOError => e
        raise e
      end
      got_activity ? :activity : :timeout
    end

    def interrupt_idle!
      @imap&.idle_done
    rescue StandardError
    end

    private

    def ensure_imap!
      raise "Not connected" unless @imap
    end

    def self.truthy?(v)
      %w[1 true yes on].include?(v.to_s.downcase)
    end
    def truthy?(v) = self.class.truthy?(v)
  end
end
