require "rails_helper"
require "rake"
require "net/imap"

RSpec.describe "mail:check_echoes" do
  before(:all) do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
  end

  let(:imap) { instance_double(Net::IMAP) }
  let(:list) { create(:mailing_list, email: "pgsql-hackers@lists.postgresql.org", post_address: "post@example.org") }
  let(:parent) { create(:message, message_id: "<parent@example.org>") }
  let(:sender) { create(:alias, email: "TEST@example.com") }
  let!(:sent) do
    create(:message, message_id: "<a@example.com>", sender: sender, reply_to: parent, topic: parent.topic,
      reply_to_message_id: parent.message_id, sent_at: 1.day.ago, sent_to_address: '"User, One" <user@example.org>, POST@example.org',
      mailing_lists: [ list ], subject: "Re: Aw: FWD: Hello", body: "Body\r\n")
  end
  let(:mails) { { 3 => delivery } }

  def delivery(**options)
    list_mail(**{ mark: true, headers: "In-Reply-To: <parent@example.org>", date: sent.sent_at.rfc2822 }.merge(options))
  end

  def fetch(uid, name, data)
    Net::IMAP::FetchData.new(1, { "UID" => uid, name => data })
  end

  before do
    allow(Net::IMAP).to receive(:new).and_return(imap)
    allow(imap).to receive(:login)
    allow(imap).to receive(:logout)
    allow(imap).to receive(:disconnect)
    allow(imap).to receive(:examine).with("INBOX")
    allow(imap).to receive(:responses).with("EXISTS") { [ mails.size ] }
    allow(imap).to receive(:uid_search).with([ "ALL" ]) { mails.keys }
    allow(imap).to receive(:uid_fetch).with(kind_of(Array), "BODY.PEEK[HEADER.FIELDS (MESSAGE-ID)]") do |ids, _|
      ids.map { |uid| fetch(uid, "BODY[HEADER.FIELDS (MESSAGE-ID)]", mails.fetch(uid)[/^Message-ID: .*$/i].to_s + "\n\r\n") }
    end
    allow(imap).to receive(:uid_fetch).with(Integer, "BODY.PEEK[]") do |uid, _|
      [ fetch(uid, "BODY[]", mails.fetch(uid)) ]
    end
  end

  def run_check(mode = "log", key: ListMailHelper::LIST_MARK_KEY)
    with_env("LIST_MAIL_CHECK" => mode, "LIST_MARK_KEY" => key, "LIST_MARK_KEY_PREVIOUS" => nil,
             "IMAP_MAILBOX_LABEL" => "INBOX", "HACKORUM_ENV" => "production") do
      task = Rake::Task["mail:check_echoes"]
      task.reenable
      task.invoke
    end
  end

  def fails(reason, mode = "log", **args)
    expect { expect { run_check(mode, **args) }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) } }
      .to output(/#{reason}/).to_stdout
  end

  it "checks wrapped plain text against the submission without writing" do
    prefix = "x" * 81
    sent.update!(body: "#{prefix} end")
    mails[3] = delivery(headers: "In-Reply-To: <parent@example.org>\r\nContent-Type: text/plain", body: "#{prefix}\r\nend")
    queries = captured_queries { expect { run_check }.to output(/matched=1/).to_stdout }
    expect(queries.grep(/\b(UPDATE|DELETE|INSERT)\b/i)).to be_empty
  end

  it "checks both modes with no writes, flags, SELECT, moves or cursor changes" do
    expect(imap).to receive(:examine).with("INBOX").twice
    expect(imap).to receive(:disconnect).twice
    create(:message, state: "pending", sent_at: 1.day.ago)
    create(:message, sent_at: 31.days.ago)
    queries = captured_queries do
      %w[enforce log].each do |mode|
        expect { run_check(mode) }.to output(/sends=1 .*matched=1/).to_stdout
      end
    end
    expect(queries.grep(/\b(UPDATE|DELETE|INSERT)\b/i)).to be_empty
  end

  it "checks the submission after confirmation, never the corrected mail against itself" do
    sent.update_columns(state: Message::STATE_PENDING, body: "before", subject: "original")
    EmailIngestor.new.ingest_raw(delivery, mailing_list: list, verified_list: list, trust_date: true)
    expect(sent.reload).to be_sent
    expect(sent.body.strip).to eq("Body")
    fails("subject=1 text=1")
    OutgoingAttempt.sole.update_columns(content: nil)
    fails("evidence=1")
  end

  it "requires production, a key and a positive example" do
    expect(imap).not_to receive(:examine)
    allow(Hackorum).to receive(:staging?).and_return(true)
    fails("staging")
    allow(Hackorum).to receive(:staging?).and_return(false)
    fails("key", key: nil)
    sent.update_columns(state: "pending")
    fails("matched=0")
  end

  it "requires the marked list among the selected lists on this copy in log mode" do
    mails[3] = delivery(to: "other@example.com")
    fails("list=1")
    expect { run_check("enforce") }.to output(/matched=1/).to_stdout
  end

  it "does not combine proof from different copies or print their contents" do
    mails[3] = delivery(body: "private footer")
    mails[5] = delivery(mark: false)
    expect { expect { run_check }.to raise_error(SystemExit) }
      .to output("id=#{sent.id} mark text\nsends=1 checked=2 matched=0 mark=1 text=1\n").to_stdout
  end

  it "uses the whole subject and text independently" do
    mails[3] = delivery(body: "Body ")
    fails("text=1")
    mails[3] = delivery.sub("Subject: Hello", "Subject: [list] Hello")
    fails("subject=1")
    mails[3] = delivery.sub("Subject: Hello", "Subject: Re:  hello ")
    expect { run_check }.to output(/matched=1/).to_stdout
  end

  it "checks the mark, trusted mailbox and sender" do
    fails("mark=1", key: "wrong key")
    mails[3] = delivery(dkim: "other.com")
    fails("author=1")
    mails[3] = delivery(from: "different@example.com")
    fails("sender=1")
    mails[3] = delivery(from: "test@example.com, different@example.com")
    fails("author=1")
  end

  it "requires saved recipients, the imported list and the saved parent in the topic" do
    sent.update_columns(sent_to_address: "other@example.com")
    fails("recipient=1")
    sent.update_columns(sent_to_address: list.post_address)
    sent.mailing_lists.clear
    fails("list=1")
    sent.mailing_lists << list
    mails[3] = delivery(headers: nil)
    fails("parent=1")
    mails[3] = delivery(headers: "In-Reply-To: <wrong@example.org>")
    fails("parent=1")
    mails[3] = delivery
    parent.update_column(:topic_id, create(:topic).id)
    fails("parent=1")
  end

  it "checks the original Date before clipping and rejects invented dates" do
    [ "", "bad", "2 Jan", (sent.sent_at + 25.hours).rfc2822, (sent.sent_at - 25.hours).rfc2822 ].each do |date|
      mails[3] = delivery(date: date)
      fails("date=1")
    end
  end

  it "compares the whole ordered file list with the reconstructed MIME" do
    create(:attachment, message: sent, file_name: "a.patch", content_type: "text/plain", body: Base64.encode64("diff\r\n"))
    fails("files=1")
    mails[3] = delivery(headers: "In-Reply-To: <parent@example.org>\r\nContent-Type: multipart/mixed; boundary=z",
      body: [ "--z", "Content-Type: text/plain", "", "Body", "--z", "Content-Type: text/plain; charset=utf-8",
              "Content-Disposition: attachment; filename=a.patch", "", "diff", "", "--z--" ].join("\r\n"))
    expect { run_check }.to output(/matched=1/).to_stdout
    mails[3].sub!("diff", "different")
    fails("files=1")
  end

  it "matches a long normalized ID only in full" do
    prefix = "a" * 3000
    sent.update_column(:message_id, "#{prefix}1@example.com")
    mails[3] = delivery(id: "#{prefix}2@example.com")
    fails("missing=1")
    mails[3] = delivery(id: sent.message_id)
    expect { run_check }.to output(/matched=1/).to_stdout
  end

  it "checks the full stored delivered ID and rejects ambiguous rows" do
    mails[3] = delivery(id: "other@example.com")
    fails("missing=1")
    mails[3] = delivery
    create(:message, message_id: "a@example.com")
    fails("ambiguous=1")
  end

  it "fails a partial scan even after a match and keeps IMAP errors private" do
    mails[4] = delivery
    allow(imap).to receive(:uid_fetch).with(4, "BODY.PEEK[]").and_return([])
    fails("incomplete")
    allow(imap).to receive(:uid_search).and_raise(IOError, "private")
    expect { expect { run_check }.to raise_error(SystemExit) }.to output("incomplete\n").to_stdout
  end

  it "fails missing search results and missing headers" do
    allow(imap).to receive(:responses).with("EXISTS").and_return([ 2 ])
    fails("incomplete")
    allow(imap).to receive(:responses).with("EXISTS").and_return([ 1 ])
    allow(imap).to receive(:uid_fetch).with([ 3 ], "BODY.PEEK[HEADER.FIELDS (MESSAGE-ID)]").and_return([])
    fails("incomplete")
  end

  it "rejects offsets that Mail changes or ignores" do
    %w[+9999 +2500 -9999 +0060].each do |offset|
      mails[3] = delivery(date: sent.sent_at.utc.rfc2822.sub(/[+-]0000$/, offset))
      fails("date=1")
    end
  end

  it "accepts the server's capitalization of Message-ID" do
    allow(imap).to receive(:uid_fetch).with([ 3 ], "BODY.PEEK[HEADER.FIELDS (MESSAGE-ID)]")
      .and_return([ fetch(3, "BODY[HEADER.FIELDS (Message-ID)]", "Message-ID: <a@example.com>\r\n\r\n") ])
    expect { run_check }.to output(/matched=1/).to_stdout
  end

  it "checks a multi-list send against deliveries from each list" do
    second = create(:mailing_list, identifier: "pgsql-bugs", email: "pgsql-bugs@lists.postgresql.org",
                    post_address: "bugs@example.org")
    sent.mailing_lists << second
    sent.update_columns(sent_to_address: "user@example.org, #{second.post_address}, #{list.post_address}")
    mails[3] = delivery(to: "#{list.email}, #{second.email}", list: "pgsql-hackers")
    mails[4] = delivery(to: "#{list.email}, #{second.email}", list: "pgsql-bugs")

    expect { run_check("enforce") }.to output(/sends=1 checked=2 matched=1/).to_stdout
    expect { run_check("log") }.to output(/sends=1 checked=2 matched=1/).to_stdout
  end
end
