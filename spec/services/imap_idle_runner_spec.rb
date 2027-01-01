# frozen_string_literal: true

require 'rails_helper'

RSpec.describe ImapIdleRunner, type: :service do
  let(:imap_client) { instance_double(Imap::Client, receiver: "test", uidvalidity: 1, folder?: false, folder_status: nil) }
  let(:check) { list_mail_check("log") }

  before do
    # Ensure the advisory lock yields in tests
    allow(AdvisoryLock).to receive(:with_lock).and_wrap_original do |m, *args, &blk|
      blk.call
    end
  end

    let!(:default_list) { create(:mailing_list, identifier: "pgsql-test", display_name: "test", email: "you@example.com") }

    it 'processes new UIDs, marks seen, and updates last_uid' do
      state = ImapSyncState.for_label('INBOX')
      expect(state.last_uid).to eq(0)

      # IMAP interactions
      allow(imap_client).to receive(:connect!).and_return(true)
      allow(imap_client).to receive(:disconnect!).and_return(true)
    expect(imap_client).to receive(:uids_after).with(0).and_return([ 101 ])
    # Build a small raw email
    raw = <<~MAIL
      From: Test <test@example.com>
      To: You <you@example.com>
      Subject: Hello
      Date: Fri, 1 Jan 2021 12:00:00 +0000
      Message-ID: <uid-101@example.com>
      MIME-Version: 1.0
      Content-Type: text/plain; charset=UTF-8

      Body
    MAIL
      expect(imap_client).to receive(:uid_fetch_rfc822).with(101).and_return(raw)
      expect(imap_client).to receive(:mark_seen).with(101)
      # After first catch-up, idle once and timeout, then incremental sync finds nothing
      expect(imap_client).to receive(:idle_once).and_return(:timeout)
    allow(imap_client).to receive(:uids_after).with(101).and_return([])

      runner = described_class.new(client: imap_client, label: 'INBOX', check: check)
      runner.run(max_cycles: 1, idle_timeout: 1)

      state.reload
      expect(state.last_uid).to eq(101)
      # Mail.message_id returns value without angle brackets; DB stores it likewise
      expect(Message.find_by(message_id: 'uid-101@example.com')).to be_present
    end

  describe "error handling" do
    let!(:default_list) { create(:mailing_list, identifier: "pgsql-test", display_name: "test", email: "you@example.com") }

    before do
      allow(imap_client).to receive(:connect!).and_return(true)
      allow(imap_client).to receive(:disconnect!).and_return(true)
    end

    it "does not advance last_uid past a uid that failed on a connection error" do
      allow(imap_client).to receive(:uids_after).with(0).and_return([ 301, 302 ])
      allow(imap_client).to receive(:uid_fetch_rfc822).with(301).and_raise(IOError, "connection closed")

      runner = described_class.new(client: imap_client, label: 'INBOX', check: check)
      expect { runner.run(max_cycles: 0, idle_timeout: 1) }.to raise_error(IOError)

      expect(ImapSyncState.for_label('INBOX').reload.last_uid).to eq(0)
    end

    it "advances past a uid that is gone from the server" do
      allow(imap_client).to receive(:uids_after).with(0).and_return([ 401 ])
      allow(imap_client).to receive(:uids_after).with(401).and_return([])
      allow(imap_client).to receive(:uid_fetch_rfc822).with(401).and_return(nil)

      runner = described_class.new(client: imap_client, label: 'INBOX', check: check)
      runner.run(max_cycles: 0, idle_timeout: 1)

      expect(ImapSyncState.for_label('INBOX').reload.last_uid).to eq(401)
    end
  end

  describe "mailing list resolution from To/CC" do
    let!(:hackers_list) { create(:mailing_list, identifier: "pgsql-hackers", display_name: "hackers", email: "pgsql-hackers@lists.postgresql.org") }
    let!(:bugs_list) { create(:mailing_list, identifier: "pgsql-bugs", display_name: "bugs", email: "pgsql-bugs@lists.postgresql.org") }

    it "resolves list from alternate email in CC" do
      hackers_list.update!(alternate_emails: [ "pgsql-hackers@postgresql.org" ])
      state = ImapSyncState.for_label("INBOX")
      allow(imap_client).to receive(:connect!).and_return(true)
      allow(imap_client).to receive(:disconnect!).and_return(true)
      expect(imap_client).to receive(:uids_after).with(0).and_return([ 203 ])
      raw = <<~MAIL
        From: Test <test@example.com>
        To: peter@eisentraut.org
        CC: pgsql-hackers@postgresql.org
        Subject: Re: SQL Property Graph Queries
        Date: Fri, 1 Jan 2021 12:00:00 +0000
        Message-ID: <uid-203@example.com>
        MIME-Version: 1.0
        Content-Type: text/plain; charset=UTF-8

        Body
      MAIL
      expect(imap_client).to receive(:uid_fetch_rfc822).with(203).and_return(raw)
      expect(imap_client).to receive(:mark_seen).with(203)
      expect(imap_client).to receive(:idle_once).and_return(:timeout)
      allow(imap_client).to receive(:uids_after).with(203).and_return([])

      runner = described_class.new(client: imap_client, label: "INBOX", check: check)
      runner.run(max_cycles: 1, idle_timeout: 1)

      msg = Message.find_by(message_id: "uid-203@example.com")
      expect(msg).to be_present
      expect(msg.mailing_lists).to include(hackers_list)
    end

    it "skips message when no list can be resolved" do
      state = ImapSyncState.for_label("INBOX")
      allow(imap_client).to receive(:connect!).and_return(true)
      allow(imap_client).to receive(:disconnect!).and_return(true)
      expect(imap_client).to receive(:uids_after).with(0).and_return([ 202 ])
      raw = <<~MAIL
        From: Test <test@example.com>
        To: someone@example.com
        Subject: No List
        Date: Fri, 1 Jan 2021 12:00:00 +0000
        Message-ID: <uid-202@example.com>
        MIME-Version: 1.0
        Content-Type: text/plain; charset=UTF-8

        Body
      MAIL
      expect(imap_client).to receive(:uid_fetch_rfc822).with(202).and_return(raw)
      expect(imap_client).to receive(:idle_once).and_return(:timeout)
      allow(imap_client).to receive(:uids_after).with(202).and_return([])

      runner = described_class.new(client: imap_client, label: "INBOX", check: check)
      runner.run(max_cycles: 1, idle_timeout: 1)

      expect(Message.find_by(message_id: "uid-202@example.com")).to be_nil
      state.reload
      expect(state.last_uid).to eq(202)
    end
  end

  describe "list mail check" do
    let!(:hackers) { create(:mailing_list, identifier: "pgsql-hackers", email: "pgsql-hackers@lists.postgresql.org") }
    let!(:bugs) { create(:mailing_list, identifier: "pgsql-bugs", email: "pgsql-bugs@lists.postgresql.org") }
    let(:imap) { FakeImap.new }
    let(:state) { ImapSyncState.for_label("INBOX").reload }

    def run(mode = "enforce", cycles: 1)
      runner = described_class.new(client: imap, label: "INBOX", check: list_mail_check(mode))
      allow(runner).to receive(:sleep)
      runner.run(max_cycles: cycles, idle_timeout: 1)
    end

    def message(id = "a@example.com") = Message.find_by(message_id: id)

    context "with enforce" do
      it "imports marked mail into the list of the mark and keeps it in the inbox" do
        imap.deliver("INBOX", list_mail(list: "pgsql-bugs", mark: true))
        run
        expect(message.mailing_lists).to eq([ bugs ])
        expect(imap.mails("INBOX").size).to eq(1)
        expect(state).to have_attributes(list_mail_mode: "enforce", list_mail_log_since: nil, refused_total: 0)
      end

      it "adds a list for each copy of a cross-post, in both orders" do
        lists = %w[pgsql-hackers pgsql-bugs]
        [ lists, lists.reverse ].each_with_index do |order, i|
          order.each { |list| imap.deliver("INBOX", list_mail(list: list, id: "x#{i}@example.com", mark: true, to: "pgsql-hackers@lists.postgresql.org, pgsql-bugs@lists.postgresql.org")) }
        end
        run
        expect([ message("x0@example.com"), message("x1@example.com") ]).to all(have_attributes(mailing_lists: contain_exactly(hackers, bugs)))
      end

      it "refuses mail without a mark, counts it and does not import it" do
        run
        imap.deliver("INBOX", list_mail(return_path: "x@example.com"))
        run
        expect(message).to be_nil
        expect(imap.mails("INBOX")).to be_empty
        expect(imap.mails("Refused").size).to eq(1)
        expect(state).to have_attributes(refused_count: 1, refused_total: 1, last_uid: 1)
        expect(state.refused_last_at).to be_within(1.minute).of(Time.current)
      end

      it "leaves mail that claims no list in the inbox" do
        imap.deliver("INBOX", list_mail(return_path: "x@example.com", to: "receiver@hackorum.test"))
        run
        expect(Message.count).to eq(0)
        expect(imap.mails("INBOX").size).to eq(1)
      end

      it "refuses the missing copy of a cross-post, the first copy stays imported" do
        imap.deliver("INBOX", list_mail(mark: true))
        imap.deliver("INBOX", list_mail(list: "pgsql-bugs"))
        run
        expect(message.mailing_lists).to eq([ hackers ])
        expect(imap.mails("Refused").size).to eq(1)
      end

      it "tries the same mail again if the move fails" do
        imap.deliver("INBOX", list_mail)
        imap.deliver("INBOX", list_mail(id: "b@example.com", mark: true))
        imap.before_move = -> { raise IOError, "closed" }
        expect { run(cycles: 0) }.to raise_error(IOError)
        expect(state.last_uid).to eq(0)
        expect(imap.mails("INBOX").size).to eq(2)

        imap.before_move = nil
        run
        expect(imap.mails("Refused").size).to eq(1)
        expect(message("b@example.com")).to be_present
      end

      it "goes on after a move whose answer got lost, and still counts it" do
        imap.deliver("INBOX", list_mail)
        imap.after_move = -> { raise IOError, "closed" }
        expect { run(cycles: 0) }.to raise_error(IOError)
        imap.after_move = nil
        run
        expect(imap.mails("Refused").size).to eq(1)
        expect(state.refused_total).to eq(1)
        expect(state.refused_last_at).to be_present
      end

      it "takes marked mail out of Junk and imports it in the same round" do
        imap.deliver("Junk", list_mail(mark: true))
        imap.deliver("Junk", list_mail(id: "b@example.com"))
        imap.deliver("Junk", list_mail(id: "c@example.com", return_path: "x@example.com"))
        run(cycles: 0)
        expect(message).to be_present
        expect(imap.mails("INBOX").size).to eq(1)
        expect(imap.mails("Refused").size).to eq(1)
        expect(imap.mails("Junk").keys).to eq([ 3 ])
      end

      it "looks into Junk after each idle, without touching the time of the last ingest" do
        run(cycles: 0)
        ImapSyncState.update_all(updated_at: 1.day.ago)
        imap.deliver("Junk", list_mail)
        run
        expect(imap.mails("Refused").size).to eq(1)
        expect(state.updated_at).to be < 1.hour.ago
      end

      it "gives an account nothing for a From address that nothing proves" do
        user = create(:user)
        create(:alias, user: user, name: "Test", email: "test@example.com")
        imap.deliver("INBOX", list_mail(mark: true, dkim: "other.org"))
        imap.deliver("INBOX", list_mail(id: "b@example.com", mark: true))
        run
        expect(MessageReadRange.covering?(user: user, topic: message.topic, message_id: message.id)).to be(false)
        expect(TopicStar.where(user: user).pluck(:topic_id)).to eq([ message("b@example.com").topic_id ])
      end
    end

    context "with log" do
      it "imports as before, moves nothing and counts what enforce would do" do
        imap.deliver("INBOX", list_mail(return_path: "x@example.com"))
        imap.deliver("INBOX", list_mail)
        imap.deliver("INBOX", list_mail(id: "b@example.com", mark: true, to: "me@example.com"))
        imap.deliver("INBOX", list_mail(id: "c@example.com", mark: true, dkim: ""))
        imap.deliver("INBOX", list_mail(id: "d@example.com", mark: true))
        imap.deliver("Junk", list_mail(id: "e@example.com", mark: true))
        imap.deliver("Junk", list_mail(id: "f@example.com"))
        imap.deliver("Junk", list_mail(id: "g@example.com", return_path: "x@example.com"))
        run("log")

        expect(Message.pluck(:message_id)).to contain_exactly("a@example.com", "c@example.com", "d@example.com")
        expect(imap.mails("INBOX").size).to eq(5)
        expect(imap.mails("Junk").size).to eq(3)
        expect(imap).not_to be_folder("Refused")
        expect(state.list_mail_counts).to eq("refused" => 1, "archived_unmarked" => 1, "marked_not_imported" => 1,
                                             "untrusted_author" => 1, "junk_marked" => 1, "junk_unmarked" => 1)
        expect(state.list_mail_log_since).to be_within(1.minute).of(Time.current)
      end

      it "keeps the lists of To and Cc and the trust in the author" do
        user = create(:user)
        create(:alias, user: user, name: "Test", email: "test@example.com")
        imap.deliver("INBOX", list_mail(to: "pgsql-hackers@lists.postgresql.org, pgsql-bugs@lists.postgresql.org"))
        run("log")
        expect(message.mailing_lists).to contain_exactly(hackers, bugs)
        expect(TopicStar.where(user: user)).to exist
      end

      it "imports even if the check itself fails" do
        allow_any_instance_of(ListMail::Check).to receive(:inbox).and_raise("broken")
        imap.deliver("INBOX", list_mail)
        run("log")
        expect(message).to be_present
      end

      it "keeps the start of the log mode and the counts over a restart" do
        imap.deliver("INBOX", list_mail)
        run("log")
        ImapSyncState.update_all(list_mail_log_since: 20.days.ago)
        run("log")
        expect(state.list_mail_log_since).to be < 19.days.ago
        expect(state.list_mail_counts).to eq("refused" => 1)
      end

      it "leaves Junk to a later enforce, also what it counted" do
        imap.deliver("Junk", list_mail(mark: true, to: "me@example.com"))
        imap.deliver("Junk", list_mail(id: "b@example.com", mark: true))
        imap.deliver("Junk", list_mail(id: "c@example.com"))
        imap.deliver("Junk", list_mail(id: "d@example.com", list: "pgsql-novice", mark: true))
        run("log")
        expect(state.list_mail_counts).to eq("junk_marked" => 2, "junk_unmarked" => 1)
        expect(Message.count).to eq(0)
        run
        expect(Message.pluck(:message_id)).to contain_exactly("a@example.com", "b@example.com")
        expect(imap.mails("Refused").size).to eq(1)
        expect(imap.mails("Junk").keys).to eq([ 4 ])
        expect(state.reload).to have_attributes(list_mail_mode: "enforce", list_mail_log_since: nil)
      end
    end
  end
end
