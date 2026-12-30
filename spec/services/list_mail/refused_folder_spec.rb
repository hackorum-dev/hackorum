# frozen_string_literal: true

require "rails_helper"

RSpec.describe ListMail::RefusedFolder do
  let!(:list) { create(:mailing_list, identifier: "pgsql-hackers", email: "pgsql-hackers@lists.postgresql.org") }
  let(:imap) { FakeImap.new }
  let(:folder) { described_class.new(client: imap) }
  let(:received) do
    "Received: from mail.hackorum.test ([172.18.0.5])\r\n\tby mail.hackorum.test with LMTP id abc\r\n\tfor <receiver@hackorum.test>\r\n" \
      "Received: from fake.example.com (unknown [203.0.113.66])\r\n\tby mail.hackorum.test (Postfix) with ESMTPS id 1\r\n" \
      "Received: from other.example.com (other.example.com [198.51.100.1]) by x with ESMTP id 2"
  end

  it "says so if nothing was refused yet" do
    expect { folder.entries }.to raise_error(described_class::Error, /no folder/)
  end

  it "lists the mails without control characters" do
    imap.deliver("Refused", list_mail(return_path: "x@example.com", headers: received, from: "=?UTF-8?Q?a=1B[31m?= \e[2J <a@example.com>")
      .sub("Subject: Hello", "Subject: =?UTF-8?Q?Hi=1B]0;x=07=E2=80=AEevil?="))
    entry = folder.entries.first
    expect(entry).to have_attributes(uid: 1, received_at: Time.utc(2026, 1, 2), envelope_sender: "x@example.com", server: "203.0.113.66")
    expect(entry.from).to include("a@example.com")
    expect(entry.subject).to start_with("Hi")
    expect([ entry.from, entry.subject ].join).not_to match(/[\p{Cc}\p{Cf}]/)
  end

  it "shows no server for a mail from a login" do
    login = received.sub(/Received: from fake.*ESMTPS id 1/m, "Received: by mail.hackorum.test (Postfix) with ESMTPSA id 1; Fri")
    imap.deliver("Refused", list_mail(headers: login))
    imap.deliver("Refused", list_mail(headers: received.sub("fake.example.com", "[203.0.113.9] with LMTP ")))
    expect(folder.entries.map(&:server)).to eq([ "", "" ])
  end

  it "imports without trust in the author, then moves the mail" do
    user = create(:user)
    create(:alias, user: user, name: "Test", email: "test@example.com")
    uid = imap.deliver("Refused", list_mail)
    imap.before_move = -> { expect(Message.where(message_id: "a@example.com")).to exist }

    expect(folder.accept(uid, list).mailing_lists).to eq([ list ])
    expect(TopicStar.count).to eq(0)
    expect(imap.mails("Refused")).to be_empty
    expect(imap.mails("Accepted").size).to eq(1)
    expect { folder.accept(uid, list) }.to raise_error(described_class::Error, /no mail 1/)
  end

  it "can run again if the move failed" do
    uid = imap.deliver("Refused", list_mail)
    imap.before_move = -> { raise IOError, "closed" }
    expect { folder.accept(uid, list) }.to raise_error(described_class::Error, /imported, but still in Refused/)
    imap.before_move = nil
    expect { folder.accept(uid, list) }.not_to change(Message, :count)
    expect(imap.mails("Accepted").size).to eq(1)
  end

  it "keeps a mail that can not be imported" do
    uid = imap.deliver("Refused", list_mail(id: nil))
    expect { folder.accept(uid, list) }.to raise_error(described_class::Error, /no Message-ID/)
    imap.deliver("Refused", list_mail(id: nil, headers: "Message-ID: <x@example.com>\r\nMessage-ID:  "))
    expect { folder.accept(uid + 1, list) }.to raise_error(described_class::Error, /no Message-ID/)
    expect(Message.count).to eq(0)

    imap.deliver("Refused", list_mail)
    allow_any_instance_of(EmailIngestor).to receive(:ingest_raw).and_raise("broken")
    expect { folder.accept(uid + 2, list) }.to raise_error(described_class::Error, /not imported: RuntimeError: broken/)
    expect(imap.mails("Refused").size).to eq(3)
  end
end
