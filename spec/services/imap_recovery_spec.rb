require "rails_helper"

RSpec.describe ImapIdleRunner do
  let(:imap) { FakeImap.new }
  let!(:list) { create(:mailing_list, identifier: "pgsql-hackers", email: "pgsql-hackers@lists.postgresql.org") }
  let(:state) { ImapSyncState.for_label("INBOX") }

  it "retires an interrupted inbox when selection confirms it disappeared" do
    imap.deliver("INBOX", list_mail(mark: true))
    allow(imap).to receive(:uid_fetch_rfc822).and_raise(IOError)
    expect { sync }.to raise_error(IOError)
    allow(imap).to receive(:connect!).and_raise(Imap::Client::MissingMailbox)
    expect { sync }.to raise_error(Imap::Client::MissingMailbox)
    expect(ImapAttempt.unresolved.sole.reason).to eq("changed")
    expect(state.reload.sources).not_to have_key("INBOX")
  end

  it "keeps malformed header contents out of diagnostics" do
    imap.deliver("INBOX", list_mail(mark: true, headers: "bad name: original text"))
    expect { sync }.not_to output(/original text/).to_stderr
  end

  it "backs off and catches up without waiting for another delivery" do
    imap.deliver("INBOX", list_mail(mark: true))
    tries = 0
    allow(imap).to receive(:uid_fetch_rfc822).and_wrap_original do |original, uid|
      tries += 1
      raise IOError if tries < 3
      original.call(uid)
    end
    worker = runner
    allow(worker).to receive(:sleep)
    allow(imap).to receive(:idle_once) { worker.stop! }
    worker.run
    expect(Message.count).to eq(1)
    expect(tries).to eq(3)
  end

  it "retains an import failure and rolls back its partial data" do
    imap.deliver("INBOX", list_mail(mark: true))
    allow(TopicLinks).to receive(:sync_mentions!).and_raise("content")
    sync
    expect(Message.count).to eq(0)
    expect(Topic.count).to eq(0)
    record = ImapAttempt.unresolved.sole
    expect(record.reason).to eq("RuntimeError")
    expect(record.stage).to eq("import")
    expect(state.reload.last_uid).to eq(1)
  end

  it "records a retry failure when a missed mark no longer verifies" do
    imap.deliver("INBOX", list_mail(mark: true, to: "other@example.com"))
    sync("log")
    record = ImapAttempt.unresolved.sole
    expect(ImapAttempt.failures.count).to eq(0)
    imap.mails("INBOX")[1] = list_mail
    expect(runner.retry_mail(record.id)).to eq(:failed)
    expect(ImapAttempt.failures.sole).to eq(record)
    expect(imap.mails("INBOX").size).to eq(1)
  end

  it "keeps a failed Junk move out of a mode rescan even after acknowledgement" do
    imap.deliver("Junk", list_mail(mark: true))
    imap.before_move = -> { raise IOError }
    expect { sync }.to raise_error(IOError)
    sync("log")
    ImapAttempt.unresolved.sole.acknowledge!
    imap.before_move = nil
    sync
    expect(imap.mails("Junk").size).to eq(1)
    expect(ImapAttempt.unresolved.count).to eq(0)
  end


  def runner(mode = "enforce")
    described_class.new(client: imap, label: "INBOX", check: list_mail_check(mode))
  end

  def sync(mode = "enforce")
    runner(mode).run(max_cycles: 0)
  end

  it "stops fetching after three interrupted attempts and imports the next UID" do
    imap.deliver("INBOX", list_mail(mark: true))
    imap.deliver("INBOX", list_mail(id: "next@example.com", mark: true))
    allow(imap).to receive(:uid_fetch_rfc822).and_call_original
    allow(imap).to receive(:uid_fetch_rfc822).with(1).and_raise(SystemStackError)
    3.times { expect { sync }.to raise_error(SystemStackError) }
    sync
    expect(Message.sole.message_id).to eq("next@example.com")
    expect(state.reload.last_uid).to eq(2)
    record = ImapAttempt.unresolved.sole
    expect(record).to have_attributes(uid: 1, attempts: 3)
    allow(imap).to receive(:uid_fetch_rfc822).with(1).and_call_original
    expect(runner.retry_mail(record.id)).to eq(:import)
    expect(runner.retry_mail(record.id)).to eq(:done)
    expect(Message.count).to eq(2)
    expect(state.reload.last_uid).to eq(2)
  end

  it "keeps a move with a lost reply visible at the end of Junk" do
    imap.deliver("Junk", list_mail(mark: true))
    imap.after_move = -> { raise IOError }
    expect { sync }.to raise_error(IOError)
    imap.after_move = nil
    sync
    expect(Message.count).to eq(1)
    expect(ImapAttempt.unresolved.sole).to have_attributes(folder: "Junk", reason: "missing")
  end

  it "retires an interrupted attempt on UIDVALIDITY change" do
    imap.deliver("INBOX", list_mail(mark: true))
    allow(imap).to receive(:uid_fetch_rfc822).and_raise(IOError)
    expect { sync }.to raise_error(IOError)
    allow(imap).to receive(:uid_fetch_rfc822).and_call_original
    allow(imap).to receive(:uidvalidity).and_return(2)
    sync
    expect(Message.count).to eq(1)
    record = ImapAttempt.unresolved.sole
    expect(runner.retry_mail(record.id)).to eq(:changed)
    record.acknowledge!
    expect(ImapAttempt.unresolved).to be_empty
  end

  it "records a missing association even when log imported another list" do
    other = create(:mailing_list, email: "other@example.com")
    imap.deliver("INBOX", list_mail(mark: true, to: other.email))
    sync("log")
    expect(Message.sole.mailing_lists).to eq([ other ])
    record = ImapAttempt.unresolved.sole
    expect(runner("log").retry_mail(record.id)).to eq(:missed)
    expect(runner.retry_mail(record.id)).to eq(:import)
    expect(Message.sole.mailing_lists).to contain_exactly(list, other)
    expect(ImapAttempt.unresolved).to be_empty
  end

  it "takes over an unchanged legacy position only once" do
    state.update!(last_uid: 1, junk_last_uid: 1, list_mail_mode: "enforce")
    imap.deliver("INBOX", list_mail(mark: true))
    imap.deliver("Junk", list_mail(mark: true))
    sync
    expect(Message.count).to eq(0)
    allow(imap).to receive(:uidvalidity).and_return(77)
    sync
    expect(Message.count).to eq(1)
  end

  it "keeps the Junk source across inbox labels" do
    imap.deliver("Junk", list_mail(mark: true))
    imap.before_move = -> { raise ArgumentError }
    sync
    imap.deliver("Other", list_mail(mark: true))
    imap.instance_variable_set(:@mailbox, "Other")
    described_class.new(client: imap, label: "Other", check: list_mail_check).run(max_cycles: 0)
    expect(Message.count).to eq(1)
    record = ImapAttempt.unresolved.sole
    imap.before_move = nil
    worker = described_class.new(client: imap, label: "Other", check: list_mail_check)
    expect(worker.retry_mail(record.id)).to eq(:move)
    expect(imap.mails("Other").size).to eq(2)
  end

  it "keeps a UID lost between fetch and move" do
    imap.deliver("Junk", list_mail(mark: true))
    imap.before_move = -> { imap.mails("Junk").delete(1) }
    sync
    expect(state.reload.junk_last_uid).to eq(1)
    expect(ImapAttempt.unresolved.count).to eq(1)
  end

  it "records a check error in log" do
    imap.deliver("INBOX", list_mail(mark: true, to: "other@example.org"))
    allow_any_instance_of(ListMail::Check).to receive(:inbox).and_raise("broken")
    sync("log")
    expect(ImapAttempt.failures.count).to eq(1)
  end

  it "commits retry before Seen" do
    imap.deliver("INBOX", list_mail(mark: true, to: "other@example.org"))
    sync("log")
    floor = Message.connection.open_transactions
    open = nil
    allow(imap).to receive(:mark_seen) { open = Message.connection.open_transactions }
    expect(runner.retry_mail(ImapAttempt.unresolved.sole.id)).to eq(:import)
    expect(open).to eq(floor)
  end

  it "matches requested UID and section" do
    client = Imap::Client.new(mailbox: "INBOX")
    fake_net_imap = instance_double(Net::IMAP)
    client.instance_variable_set(:@imap, fake_net_imap)
    unsolicited = Net::IMAP::FetchData.new(1, { "FLAGS" => [ :Seen ] })
    actual = Net::IMAP::FetchData.new(2, { "UID" => 42, "BODY[]" => "raw mail" })
    allow(fake_net_imap).to receive(:uid_fetch).with(42, "BODY.PEEK[]").and_return([ unsolicited, actual ])
    expect(client.uid_fetch_rfc822(42)).to eq("raw mail")
    actual_hdr = Net::IMAP::FetchData.new(2, { "UID" => 42, "BODY[HEADER]" => "From: a@b\r\n", "INTERNALDATE" => "01-Jan-2026 00:00:00 +0000" })
    allow(fake_net_imap).to receive(:uid_fetch).with(42, [ "BODY.PEEK[HEADER]", "INTERNALDATE" ]).and_return([ unsolicited, actual_hdr ])
    expect(client.uid_peek(42, "HEADER")[:raw]).to eq("From: a@b\r\n")
  end

  it "replaces a broken watchdog" do
    imap = FakeImap.new
    imap.deliver("INBOX", list_mail(id: "m1@example.com", mark: true))
    imap.deliver("INBOX", list_mail(id: "m2@example.com", mark: true))
    runner = ImapIdleRunner.new(client: imap, label: "INBOX", check: list_mail_check("enforce"))
    broken = instance_double(IO, sync: nil, close: nil)
    allow(broken).to receive(:sync=)
    allow(broken).to receive(:write).and_raise(Errno::EPIPE)
    runner.instance_variable_set(:@watchdog, broken)
    allow(runner).to receive(:sleep)
    allow(imap).to receive(:idle_once) { runner.stop!; :timeout }
    runner.run
    expect(Message.count).to eq(2)
    expect(ImapAttempt.unresolved.count).to eq(0)
  end

  it "persists manual attempts before fetch" do
    imap = FakeImap.new
    imap.deliver("INBOX", list_mail(mark: true))
    state = ImapSyncState.for_label("INBOX")
    record = ImapAttempt.create!(imap_sync_state: state, receiver: "test", folder: "INBOX", uidvalidity: 1, uid: 1, stage: "import", attempts: 3, reason: "interrupted", failed_at: Time.current)
    allow(imap).to receive(:uid_fetch_rfc822).and_raise(SystemStackError)
    runner = ImapIdleRunner.new(client: imap, label: "INBOX", check: list_mail_check("enforce"))
    expect { runner.retry_mail(record.id) }.to raise_error(SystemStackError)
    expect(record.reload.attempts).to eq(4)
  end

  [ ActiveRecord::Deadlocked, ActiveRecord::InvalidForeignKey, ActiveRecord::RecordNotUnique ].each do |error|
    it "tries again after #{error}" do
      imap = FakeImap.new
      imap.deliver("INBOX", list_mail(mark: true))
      n = 0
      allow(TopicLinks).to receive(:sync_mentions!).and_wrap_original { |o, *a| (n += 1) == 1 ? raise(error) : o.call(*a) }
      worker = ImapIdleRunner.new(client: imap, label: "INBOX", check: list_mail_check)
      allow(worker).to receive(:sleep)
      allow(imap).to receive(:idle_once) { worker.stop!; :timeout }
      worker.run
      expect(Message.count).to eq(1)
      expect(ImapAttempt.count).to eq(0)
    end
  end

  { move: true, refuse: false }.each do |action, marked|
    it "skips a Junk UID when retry finishes a #{action} after discovery" do
      imap.deliver("Junk", list_mail(mark: marked))
      state.update!(list_mail_mode: "log", junk_last_uid: 1)
      record = ImapAttempt.create!(imap_sync_state: state, receiver: imap.receiver, folder: "Junk",
        uidvalidity: 1, uid: 1, attempts: 3, stage: "fetch", reason: "interrupted", failed_at: Time.current)
      manual = described_class.new(client: imap.dup, label: "INBOX", check: list_mail_check)
      allow(imap).to receive(:uids_after).and_wrap_original do |original, cursor|
        original.call(cursor).tap do |uids|
          expect(manual.retry_mail(record.id)).to eq(action) if imap.selected == "Junk" && uids.include?(1)
        end
      end
      sync
      expect(state.reload.junk_last_uid).to eq(1)
      expect(ImapAttempt.count).to eq(0)
      expect(imap.mails("Junk")).to be_empty
      expect(Message.count).to eq(marked ? 1 : 0)
    end
  end

  it "binds the legacy inbox when first selected even if the worker dies in Junk" do
    state.update!(last_uid: 5, list_mail_mode: "enforce")
    imap.deliver("Junk", list_mail(mark: true))
    allow(imap).to receive(:uid_peek).and_raise(SystemStackError)
    expect { sync }.to raise_error(SystemStackError)
    allow(imap).to receive(:uid_peek).and_call_original
    allow(imap).to receive(:uidvalidity) { imap.selected == "INBOX" ? 2 : 1 }
    imap.deliver("INBOX", list_mail(mark: true, id: "new@example.com"))
    sync
    expect(Message.pluck(:message_id)).to include("new@example.com")
  end

  it "retires a missing shared Junk even after changing inbox label" do
    imap.deliver("Junk", list_mail(mark: true))
    allow(imap).to receive(:uid_peek).and_raise(SystemStackError)
    expect { sync }.to raise_error(SystemStackError)
    other = FakeImap.new(mailbox: "Other", folders: [ "Other" ])
    described_class.new(client: other, label: "Other", check: list_mail_check).run(max_cycles: 0)
    expect(ImapAttempt.failures.count).to eq(1)
  end

  it "reports a connection failure retrying a miss" do
    imap.deliver("INBOX", list_mail(mark: true, to: "other@example.org"))
    sync("log")
    record = ImapAttempt.unresolved.sole
    allow(imap).to receive(:connect!).and_raise(IOError)
    expect(runner.retry_mail(record.id)).to eq(:failed)
    expect(record.reload.attempts).to eq(1)
    expect(ImapAttempt.failures.count).to eq(1)
  end

  it "lists a refused mail with mixed subject bytes" do
    imap.deliver("Refused", list_mail.sub("Subject: Hello", "Subject: =?UTF-8?B?Y2Fmw6k=?= \xff".b).b)
    expect(ListMail::RefusedFolder.new(client: imap).entries.sole.subject).to eq("caf\u00e9 \uFFFD")
  end


  it "retires a replaced shared Junk after changing inbox label" do
    imap.deliver("Junk", list_mail(mark: true))
    allow(imap).to receive(:uid_peek).and_raise(SystemStackError)
    expect { sync }.to raise_error(SystemStackError)
    other = FakeImap.new(mailbox: "Other", folders: [ "Other", "Junk" ])
    allow(other).to receive(:uidvalidity).and_return(2)
    other.deliver("Junk", list_mail(mark: true, id: "new@example.com"))
    described_class.new(client: other, label: "Other", check: list_mail_check).run(max_cycles: 0)
    expect(Message.sole.message_id).to eq("new@example.com")
    expect(ImapAttempt.failures.count).to eq(1)
  end

  it "processes a message even when its gzip footer is bad" do
    data = Zlib.gzip("Index: src/bad.c\n")
    data.setbyte(-8, data.getbyte(-8) ^ 1)
    headers = "Content-Type: application/gzip\r\nContent-Disposition: attachment; filename=x.patch.gz\r\nContent-Transfer-Encoding: base64"
    imap.deliver("INBOX", list_mail(mark: true, headers: headers, body: Base64.strict_encode64(data)))
    imap.deliver("INBOX", list_mail(mark: true, id: "next@example.com"))
    sync
    expect(Message.count).to eq(2)
    expect(Attachment.count).to eq(1)
    expect(PatchSubmissionFile.count).to eq(0)
  end
  it "does not log exception text when adopting an orphan" do
    imap.deliver("INBOX", list_mail(id: "child@example.com", mark: true, headers: "In-Reply-To: <a@example.com>"))
    sync
    imap.deliver("INBOX", list_mail(mark: true))
    allow(OrphanReplyLinker).to receive(:merge_topics!).and_raise("sample failure detail")
    expect(Rails.logger).not_to receive(:error).with(/sample failure detail/)
    sync
  end
  it "does not log exception text while recording the feed event" do
    imap.deliver("INBOX", list_mail(mark: true))
    allow(FeedEvents::Recorder).to receive(:message_row).and_raise("sample failure detail")
    expect(Rails.logger).not_to receive(:warn).with(/sample failure detail/)
    sync
  end

  { move: true, refuse: false }.each do |action, marked|
    it "does not reopen a successful #{action} after changing inbox label" do
      old = ImapSyncState.for_label("INBOX")
      old.update!(sources: { "Junk" => [ "test", 1 ] }, junk_last_uid: 1, list_mail_mode: "enforce")
      attempt = ImapAttempt.create!(imap_sync_state: old, receiver: "test", folder: "Junk",
        uidvalidity: 1, uid: 2, stage: "fetch", attempts: 1)
      imap = FakeImap.new(mailbox: "Other", folders: %w[Other Junk])
      imap.deliver("Junk", list_mail(id: "first@example.org", return_path: "other@example.org"))
      imap.deliver("Junk", list_mail(mark: marked))
      manual = described_class.new(client: imap.dup, label: "Other", check: list_mail_check)
      allow(imap).to receive(:uid_peek).and_wrap_original do |orig, uid, section|
        if uid == 1
          expect(attempt.reload.reason).to eq("changed")
          expect(manual.retry_mail(attempt.id)).to eq(action)
        end
        orig.call(uid, section)
      end
      described_class.new(client: imap, label: "Other", check: list_mail_check).run(max_cycles: 0)
      expect(marked ? Message.count : imap.mails("Refused").size).to eq(1)
      expect(ImapAttempt.pluck(:folder, :uid, :reason)).to eq([])
    end
  end

  it "tries again when another import has just added the same address" do
    imap.deliver("INBOX", list_mail(mark: true))
    raced = false
    allow(Alias).to receive(:find_by).and_wrap_original do |original, *args, **where|
      found = original.call(*args, **where)
      if !raced && where[:email] == "test@example.com" && found.nil?
        raced = true
        Alias.create!(**where, person: Person.create!)
      end
      found
    end
    expect { sync }.to raise_error(ActiveRecord::RecordNotUnique)
    expect(ImapAttempt.unfinished.sole.attempts).to eq(1)
    sync
    expect(raced).to be(true)
    expect(ImapAttempt.pluck(:reason, :attempts)).to eq([])
    expect(Message.count).to eq(1)
  end
end
