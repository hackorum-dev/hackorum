require "rails_helper"

RSpec.describe MailRepair do
  let(:list) { create(:mailing_list, post_address: "list@lists.postgresql.org") }
  let(:sender) { create(:alias, email: "sender@example.org") }
  let(:parent) { create(:message, message_id: "parent@x") }
  let(:sent) { 3.hours.ago.change(usec: 123456) }
  let(:message) do
    create(:message, topic: parent.topic, sender: sender, sender_person: sender.person, message_id: "<test@x>",
      reply_to: parent, reply_to_message_id: "parent@x", sent_at: sent, sent_to_address: list.post_address,
      subject: "Re: test", body: "old\r\n", created_at: sent, mailing_lists: [ list ])
  end

  def raw
    [ "Message-ID: <test@x>", "From: sender@example.org", "Date: #{(sent - 1.minute).rfc2822}", "Subject: Re: test",
      "In-Reply-To: <parent@x>", "To: reader@example.org", "Content-Type: text/plain; charset=utf-8", "", "old", "" ].join("\r\n")
  end

  it "requires explicit selection even for plain text wrapping" do
    prefix = "x" * 81
    message.update!(body: "#{prefix} old")
    copy = Outgoing::ArchiveCopy.new(raw.sub("old", "#{prefix}\r\nold"), [ 1, 1 ])
    expect(copy.mismatch(message, selected: nil)).to eq(:text)
    expect(copy.mismatch(message, selected: true)).to be_nil
  end

  it "keeps captured work when the login is deleted" do
    user = create(:user)
    login = create(:identity, user: user, email: "a@example.com")
    msg = create(:message, message_id: "old@x", sent_via_identity_id: login.id)
    described_class.capture!
    login.delete
    expect(described_class.unfinished.ids).to eq([ msg.id ])
  end

  it "tracks old worker confirmations even on a previously finished database" do
    message.update_columns(state: "pending")
    MailRebuild.initialize_empty!
    expect(MailRebuild.complete?).to be(true)
    message.update_columns(state: "sent")
    expect(MailRebuild.complete?).to be(false)
    described_class.capture!
    expect(described_class.sole.message_id).to eq(message.id)
    expect(MailRebuild.first.completed_at).to be_nil
    EmailIngestor.new.ingest_raw(raw, mailing_list: list)
    expect(described_class.sole.outcome).to be_nil
  end

  it "commits the live outcome with the confirmation without invalidating completion" do
    message.update_columns(state: "pending")
    MailRebuild.initialize_empty!
    deliver = -> { EmailIngestor.new.ingest_raw(raw, mailing_list: list, verified_list: list, trust_date: true) }
    Message.transaction(requires_new: true) do
      deliver.call
      expect(described_class.sole.outcome).to eq("confirmed")
      raise ActiveRecord::Rollback
    end
    expect(described_class.count).to eq(0)
    expect(message.reload).to be_pending
    deliver.call
    expect(described_class.sole.outcome).to eq("confirmed")
    expect(MailRebuild.complete?).to be(true)
  end

  describe "archive repair" do
    let(:path) { File.join(Dir.mktmpdir, "test.mbox") }
    let(:source) { { "list" => list.identifier, "framing" => "postgresql", "path" => path } }
    let(:options) { { "archives" => [ source ] } }
    let(:separator) { "From sender@example.org Mon Dec 28 00:00:00 2026\n" }
    before do
      message
      File.binwrite(path, separator + raw + "\r\n")
    end
    after { FileUtils.remove_entry(File.dirname(path)) }

    def preview
      Outgoing::ArchiveRepair.new(options).preview
    end

    def reserve(original)
      OutgoingAttempt.create!(rfc_message_id: original, sender: sender.email, submitted_at: sent,
        recipients: [ list.post_address ], parent_id: parent.id, in_reply_to: parent.message_id,
        content: Outgoing::EchoContent.legacy(message))
    end

    it "settles the linked reservation and retries even when the old worker rewrote the id" do
      earlier = reserve("original@x")
      linked = reserve("original@x")
      linked.update!(message_id: message.id)
      unrelated = reserve("test@x")
      evidence = linked.content
      Outgoing::ArchiveRepair.new(options).apply!(preview)
      expect(earlier.reload).to have_attributes(content: nil, sender: nil, returned_at: be_present)
      expect(linked.reload).to have_attributes(content: evidence, sender: nil, returned_at: be_present)
      expect(unrelated.reload.returned_at).to be_nil
      travel 31.days do
        OutgoingAttempt.clear_old_evidence!
        expect(linked.reload.content).to be_nil
      end
    end

    it "settles the earlier unlinked submission of an exact id" do
      earlier = reserve("test@x")
      Outgoing::ArchiveRepair.new(options).apply!(preview)
      expect(earlier.reload).to have_attributes(content: nil, sender: nil, returned_at: be_present)
    end

    it "leaves an unlinked submission with other text" do
      earlier = reserve("test@x")
      earlier.update!(content: earlier.content.merge("text" => "x"))
      Outgoing::ArchiveRepair.new(options).apply!(preview)
      expect(earlier.reload.returned_at).to be_nil
    end

    it "checks the archive list against the unlinked submission even with explicit selection" do
      earlier = reserve("test@x")
      other = create(:mailing_list, post_address: "other@lists.postgresql.org")
      message.mailing_lists << other
      options["archives"] << source.merge("list" => other.identifier)
      options["select"] = { message.id.to_s => [ 2, 1 ] }
      Outgoing::ArchiveRepair.new(options).apply!(preview)
      expect(earlier.reload.returned_at).to be_nil
    end

    it "checks every equivalent cross-post and settles without a recent preflight row" do
      earlier = reserve("test@x")
      other = create(:mailing_list, post_address: "other@lists.postgresql.org")
      message.mailing_lists << other
      options["archives"] << source.merge("list" => other.identifier)
      travel 31.days do
        Outgoing::ArchiveRepair.new(options).apply!(preview)
        expect(earlier.reload.returned_at).to be_present
        expect(OutgoingAttempt.sole).to eq(earlier)
      end
    end

    it "keeps the original send window for an unlinked submission" do
      earlier = reserve("test@x")
      earlier.update!(submitted_at: sent - 2.days)
      Outgoing::ArchiveRepair.new(options).apply!(preview)
      expect(earlier.reload.returned_at).to be_nil
    end

    it "settles old reservations without keeping expired comparison values" do
      linked = reserve("test@x")
      linked.update!(message_id: message.id)
      travel 31.days do
        Outgoing::ArchiveRepair.new(options).apply!(preview)
        expect(linked.reload).to have_attributes(content: nil, sender: nil, returned_at: be_present)
      end
    end

    it "settles an exact replay without marking the archived fields as corrected" do
      linked = reserve("test@x")
      linked.update!(message_id: message.id)
      EmailIngestor.new.ingest_raw(raw, mailing_list: list, verified_list: list, trust_date: true)
      expect(linked.reload.returned_at).to be_present
      expect(described_class.unfinished.ids).to eq([ message.id ])
      expect(message.reload.body).to eq("old\r\n")
      File.binwrite(path, separator + raw.sub("Subject: Re: test", "Subject: test") + "\r\n")
      Outgoing::ArchiveRepair.new(options).apply!(preview)
      expect(message.reload.subject).to eq("test")
    end

    it "keeps closure separate from a verified exact replay" do
      linked = reserve("test@x")
      linked.update!(message_id: message.id)
      options["close"] = { message.id.to_s => [ "missing", "m1.0" ] }
      Outgoing::ArchiveRepair.new(options).apply!(preview)
      expect(linked.reload.returned_at).to be_nil
      ingest = ->(copy) { EmailIngestor.new.ingest_raw(copy, mailing_list: list, verified_list: list, trust_date: true) }
      ingest.call(raw.sub("old", "different"))
      expect(linked.reload.returned_at).to be_nil
      ingest.call(raw)
      expect(linked.reload).to have_attributes(content: be_present, sender: nil, returned_at: be_present)
      expect(described_class.sole.outcome).to eq("unchanged")
    end

    it "previews without writes, strips one separator, preserves ids and times and skips finished rows" do
      original = File.binread(path)
      token = preview
      expect(token).to be_present
      expect(described_class.count).to eq(0)
      updated = message.updated_at
      Outgoing::ArchiveRepair.new(options).apply!(token)
      expect(message.reload).to have_attributes(body: "old\n", message_id: "<test@x>", sent_at: sent, updated_at: updated)
      expect(message.created_at).to eq((sent - 1.minute).change(usec: 0))
      expect(message.mentioned_aliases.pluck(:email)).to eq([ "reader@example.org" ])
      expect(File.binread(path)).to eq(original)
      expect(described_class.sole.outcome).to eq("repaired")
      expect(MailRebuild.complete?).to be(false)
      expect { Outgoing::ArchiveRepair.new(options).apply!(preview) }.not_to change(MailRepairEvent, :count)
    end

    it "keeps prose and patch headers in the body and checks envelope framing" do
      body = "From the docs\r\nFrom a@example.org we heard\r\nFrom #{'a' * 40} Mon Sep 17 00:00:00 2001"
      copy = raw.sub("old", body)
      File.binwrite(path, separator + copy + "\r\n" + separator + raw + "\r\n")
      records = []
      Outgoing::ArchiveReader.new(source).each { |_, _, record| records << record }
      expect(records).to eq([ copy, raw ])
      File.binwrite(path, separator + copy + separator + raw + "\r\n")
      expect(preview).to be_nil
      File.binwrite(path, "From a@example.org invalid\n" + raw + "\r\n")
      expect(preview).to be_nil
    end

    it "allows a selected multipart footer and compares delivered copies by archived fields" do
      multipart = raw.sub("Content-Type: text/plain; charset=utf-8", "Content-Type: multipart/mixed; boundary=z\r\n\r\n--z\r\nContent-Type: text/plain")
      multipart << "--z\r\nContent-Type: text/plain\r\n\r\nfooter\r\n--z--\r\n\r\n"
      File.binwrite(path, separator + multipart)
      expect(preview).to be_nil
      File.binwrite(path, separator + multipart.sub("Subject: Re: test", "Subject: "))
      options["select"] = { message.id.to_s => [ 1, 1 ] }
      Outgoing::ArchiveRepair.new(options).apply!(preview)
      expect(message.reload).to have_attributes(subject: "No title", body: "old")
      copy = Outgoing::ArchiveCopy.new(multipart.sub("Subject: Re: test", "Subject: "), [ 1, 1 ])
      expect(copy.mismatch(message, selected: false)).to be_nil
      message.update_columns(body: "different")
      expect(copy.mismatch(message, selected: false)).to eq(:text)
    end

    it "requires the declared framing at EOF" do
      File.binwrite(path, separator + raw)
      expect(preview).to be_nil
      source["framing"] = "unpadded"
      Outgoing::ArchiveRepair.new(options).apply!(preview)
      expect(message.reload.body).to eq("old\n")
    end

    it "rechecks the selected record and target" do
      File.open(path, "ab") { |f| f.write(separator + raw.sub("old", "new") + "\r\n") }
      expect(preview).to be_nil
      options["select"] = { message.id.to_s => [ 1, 2 ] }
      token = preview
      expect(token).to be_present
      File.binwrite(path, File.binread(path).sub("new", "edited"))
      expect { Outgoing::ArchiveRepair.new(options).apply!(token) }.to raise_error(ArgumentError)
      token = preview
      message.update_columns(body: "changed")
      expect { Outgoing::ArchiveRepair.new(options).apply!(token) }.to raise_error(ArgumentError)
      Outgoing::ArchiveRepair.new(options).apply!(preview)
      expect(message.reload.body).to eq("edited\n")
    end

    it "requires one database row, matching list and exact file evidence even on selection" do
      options["select"] = { message.id.to_s => [ 1, 1 ] }
      copy = create(:message, message_id: "test@x")
      expect(preview).to be_nil
      copy.update_columns(message_id: "other@x")
      source["list"] = create(:mailing_list).identifier
      expect(preview).to be_nil
      source["list"] = list.identifier
      create(:attachment, message: message)
      expect(preview).to be_nil
    end

    it "keeps extra body newlines, decodes multipart files and refuses extra parts" do
      file = create(:attachment, message: message, file_name: "a.txt", content_type: "text/plain", body: Base64.encode64("hi\n"))
      updated = file.updated_at
      multipart = raw.sub("Content-Type: text/plain; charset=utf-8", "Content-Type: multipart/mixed; boundary=z\r\n\r\n--z\r\nContent-Type: text/plain")
      part = "--z\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Disposition: attachment; filename=a.txt\r\n\r\nhi\r\n\r\n"
      File.binwrite(path, separator + multipart + "\r\n\r\n" + part * 2 + "--z--\r\n\r\n")
      expect(preview).to be_nil
      File.binwrite(path, separator + multipart + "\r\n\r\n" + part + "--z--\r\n\r\n")
      Outgoing::ArchiveRepair.new(options).apply!(preview)
      expect(file.reload).to have_attributes(content_type: "text/plain; charset=utf-8", updated_at: updated)
      expect(message.reload.body).to eq("old\n\n")
    end

    it "rejects two records which differ only in values to be saved" do
      File.open(path, "ab") { |f| f.write(separator + raw + "\r\n\r\n") }
      expect(preview).to be_nil
      File.binwrite(path, (separator + raw + "\r\n") * 2)
      expect(preview).to be_present
    end

    it "rolls back mail and outcome together and can restart from a new preview" do
      allow(MailRepairEvent).to receive(:create!).and_raise("interrupted")
      expect { Outgoing::ArchiveRepair.new(options).apply!(preview) }.to raise_error("interrupted")
      expect(message.reload.body).to eq("old\r\n")
      expect(described_class.sole.outcome).to be_nil
      allow(MailRepairEvent).to receive(:create!).and_call_original
      Outgoing::ArchiveRepair.new(options).apply!(preview)
      expect(described_class.sole.outcome).to eq("repaired")
    end

    it "supports one approved unchanged row, audit and reopening" do
      options["archives"] = []
      expect(preview).to be_nil
      options["close"] = { message.id.to_s => [ "missing", "m123.0" ] }
      token = preview
      Outgoing::ArchiveRepair.new(options).apply!(token)
      expect(message.reload.body).to eq("old\r\n")
      expect(MailRepairEvent.sole).to have_attributes(approval: "m123.0", reason: "missing")
      MailRebuild.first.update!(completed_at: Time.current)
      described_class.reopen!(message.id)
      expect(described_class.unfinished.ids).to eq([ message.id ])
      expect(MailRebuild.first.completed_at).to be_nil
      expect { Outgoing::ArchiveRepair.new(options).apply!(token) }.to raise_error(ArgumentError)
      expect(MailRepairEvent.order(:id).pluck(:action)).to eq(%w[unchanged reopened])
    end
  end
end
