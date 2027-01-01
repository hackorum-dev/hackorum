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
end
