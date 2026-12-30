require "rails_helper"

RSpec.describe "Broken sender" do
  let!(:list) { create(:mailing_list, identifier: "pgsql-hackers", email: "pgsql-hackers@lists.postgresql.org") }

  [
    "Joe [Dev]", "Joe: Bloggs", '"Joe Bloggs', "Joe (Dev", 'Joe\\Dev',
    "=?UTF-8?Q?Joe_[Dev]?=", '"Joe" [Dev]', "Debian User :-D",
    '"Marc From":', "Marc@pyrenet.fr, From@pyrenet.fr:"
  ].map { |name| "#{name} <joe@example.org>" }.concat([
    '"Matthew" < <joe@example.org>>', "Joe <joe@example.org> (unclosed"
  ]).each do |from|
    it "keeps the live mailbox in #{from}" do
      imap = FakeImap.new
      imap.deliver("INBOX", list_mail(mark: true, from: from, dkim: "example.org"))
      ImapIdleRunner.new(label: "INBOX", client: imap, check: list_mail_check).run(max_cycles: 0)
      expect(ImapAttempt.count).to eq(0)
      expect(Message.sole.sender.email).to eq("joe@example.org")
      expect(Message.sole.trusted_author).to be(false)
    end

    it "keeps the archive mailbox in #{from}" do
      Tempfile.create("mbox") do |file|
        file.write(list_mail(from: from))
        file.flush
        expect(MboxImport.new(list, []).run([ file.path ])).to be(true)
        expect(Message.sole.sender.email).to eq("joe@example.org")
      end
    end
  end

  it "keeps usable recipients next to a broken name" do
    raw = list_mail(to: "Joe [Dev] <joe@example.org>, Bob <bob@example.org>")
    m = EmailIngestor.new.ingest_raw(raw, mailing_list: list, trust_date: true)
    expect(m.mentions.map { |x| x.alias.email }).to include("bob@example.org", "joe@example.org")
  end

  it "accepts a refused mail with a broken name without author trust" do
    imap = FakeImap.new(folders: %w[INBOX Refused Accepted])
    imap.deliver("Refused", list_mail(from: "Joe [Dev] <joe@example.org>"))
    ListMail::RefusedFolder.new(client: imap).accept(1, list)
    expect(Message.sole.sender.email).to eq("joe@example.org")
    expect(Message.sole.trusted_author).to be(false)
  end
  [ "not-an-email", "jo\0e@example.org", "#{'a' * 310}@example.org" ].each do |address|
    it "rejects an unusable recovered mailbox #{address.inspect}" do
      raw = list_mail(from: "Joe [Dev] <#{address}>")
      expect { EmailIngestor.new.ingest_raw(raw, mailing_list: list, trust_date: true) }.to raise_error(ArgumentError)
    end
  end

  it "cleans and bounds a recovered display name" do
    raw = list_mail(from: "#{"\u00fc" * 600} [Dev]\0 <joe@example.org>")
    m = EmailIngestor.new.ingest_raw(raw, mailing_list: list, trust_date: true)
    expect(m.sender.email).to eq("joe@example.org")
    expect(m.sender.name.bytesize).to eq(1024)
    expect(m.sender.name).to be_valid_encoding
    expect(m.sender.name).not_to include("\0")
  end

  it "keeps trust for a valid encoded display name" do
    imap = FakeImap.new
    imap.deliver("INBOX", list_mail(mark: true, from: "=?UTF-8?B?Sm9lIFtEZVZd?= <joe@example.org>", dkim: "example.org"))
    ImapIdleRunner.new(label: "INBOX", client: imap, check: list_mail_check).run(max_cycles: 0)
    expect(Message.sole.trusted_author).to be(true)
  end
  [ "=?UTF-8?Q?J=C3=BC?=", "=?ISO-8859-1?Q?J=FC?=", "=?unknown-8bit?Q?J=FC?=" ].each do |word|
    name = "M\u00fcller #{word} [Dev] <joe@example.org>"
    [ true, false ].each do |live|
      it "keeps the mixed-encoding sender #{word} live=#{live}" do
        m = EmailIngestor.new.ingest_raw(list_mail(from: name).b, mailing_list: list, trust_date: live)
        expect(m.sender.email).to eq("joe@example.org")
        expect(m.sender.name).to start_with("M\u00fcller J").and end_with("[Dev]")
      end

      it "keeps the mixed-encoding recipient #{word} live=#{live}" do
        m = EmailIngestor.new.ingest_raw(list_mail(to: name).b, mailing_list: list, trust_date: live)
        expect(m.mentions.map { |x| x.alias.email }).to eq([ "joe@example.org" ])
      end
    end
  end
end
