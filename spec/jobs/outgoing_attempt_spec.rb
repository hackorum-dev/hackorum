require "rails_helper"

RSpec.describe SendOutgoingMessageJob, "submission records" do
  let(:user) { create(:user) }
  let!(:feature) { create(:user_feature, user: user, feature: "email_sending") }
  let(:identity) { create(:identity, user: user, email: "alice@example.com", refresh_token: "r", access_token: "a", access_token_expires_at: 1.hour.from_now) }
  let(:sender) { create(:alias, user: user, email: identity.email, name: "Alice") }
  let(:list) { create(:mailing_list, email: "pgsql-hackers@lists.postgresql.org", post_address: "pgsql-hackers@lists.postgresql.org") }
  let(:parent) { create(:message, message_id: "<parent@x>", mailing_lists: [ list ]) }
  let!(:draft) do
    create(:outgoing_draft, user: user, identity: identity, sender_alias: sender, reply_to_message: parent,
           topic: parent.topic, subject: "Re: original subject", body: "private text", status: "sending", sending_started_at: Time.current)
  end
  let(:recipients) { Outgoing::RecipientResolver::Recipients.new(to: [ "other@example.com" ], cc: [ list.email ]) }
  let(:submitted) { [] }

  before do
    allow(Outgoing::RecipientResolver).to receive(:for).and_return(recipients)
    allow(Gmail::SendClient).to receive(:send_raw) do |_, raw|
      submitted << raw
      raise Gmail::UncertainError
    end
  end

  def run_job
    described_class.perform_now(draft.id, draft.reload.send_generation)
    draft.reload
  end

  def retry_send
    draft.update!(status: "sending", sending_started_at: Time.current, send_generation: draft.send_generation + 1)
    run_job
  end

  def incoming(raw, mode = "log", dkim: "example.com")
    mark = list_mark(id: Mail.new(raw).message_id, dkim: dkim)
    client = FakeImap.new
    client.deliver("INBOX", "X-Hackorum-List-Mark: #{mark}\r\n#{raw}")
    ImapIdleRunner.new(label: "INBOX", client: client, check: list_mail_check(mode)).run(max_cycles: 0)
    expect(ImapAttempt.unresolved).to be_empty
  end

  it "saves only comparison values before handover and keeps them after deletion" do
    create(:draft_attachment, outgoing_draft: draft, file_name: "a.txt", content: "private bytes")
    expect(Gmail::SendClient).to receive(:send_raw) do |_, raw|
      attempt = OutgoingAttempt.sole
      expect(attempt.rfc_message_id).to eq(Mail.new(raw).message_id)
      expect(attempt.in_reply_to).to eq("parent@x")
      expect(attempt.recipients).to eq([ "other@example.com", list.email ])
      expect(attempt.content.fetch("files").size).to eq(1)
      expect(attempt.to_json).not_to include("original subject", "private text", "private bytes", "a.txt")
      raise Gmail::UncertainError
    end
    run_job
    draft.destroy!
    expect(OutgoingAttempt.count).to eq(1)
  end

  it "reopens a draft over the file limit and keeps the warning about a previous handover" do
    run_job
    original = draft.rfc_message_id
    files = Array.new(129) { |i| { name: "f#{i}.txt", bytes: "x", content_type: "text/plain" } }
    expect(Drafts::AttachmentAdder.call(draft: draft, files: files)).to be_added
    expect { retry_send }.not_to change(submitted, :size)
    expect(draft).to have_attributes(status: "idle", sending_started_at: nil, rfc_message_id: original)
    expect(draft.last_send_error).to include("128 attachments", described_class::IN_DOUBT)

    draft.draft_attachments.last.destroy!
    allow(Gmail::SendClient).to receive(:send_raw)
    retry_send
    expect(draft).to be_sent
    expect(draft.sent_message.attachments.count).to eq(128)
  end

  it "checks occupancy again after success and never claims the existing row" do
    other = nil
    allow(Gmail::SendClient).to receive(:send_raw) do |_, raw|
      other = create(:message, message_id: Mail.new(raw).message_id, body: "different")
    end
    expect { run_job }.to change(Message, :count).by(1)
    expect(draft).to have_attributes(status: "sent", sent_message_id: nil, last_send_error: nil, sending_started_at: nil)
    expect(other.reload).to have_attributes(body: "different", sent_at: nil, sent_to_address: nil)
    expect(TopicStar.where(user: user)).to be_empty
    expect(OutgoingAttempt.sole.accepted_at).to be_present
  end

  it "does not retry after an unrelated import with a retained id" do
    run_job
    create(:message, message_id: draft.rfc_message_id)
    retry_send
    expect(submitted.size).to eq(1)
    expect(draft).to be_idle
    expect(draft.last_send_error).to include("conflict")
    draft.update!(subject: "edited")
    retry_send
    expect(submitted.size).to eq(2)
    expect(Mail.new(submitted.last).message_id).not_to eq(Mail.new(submitted.first).message_id)
  end

  it "keeps one reservation across saves, with each handover time" do
    run_job
    draft.touch
    identity.update!(access_token_expires_at: 5.days.from_now)
    travel 3.days do
      retry_send
      expect(submitted.map { |raw| Mail.new(raw).message_id }.uniq.size).to eq(1)
      expect(OutgoingAttempt.order(:id).pluck(:submitted_at).last).to be_within(1.second).of(Time.current)
      expect(OutgoingAttempt.count).to eq(2)
    end
  end

  %i[body prefix files recipient parent sender].each do |change|
    it "reserves a fresh id for a changed #{change}" do
      run_job
      first = draft.rfc_message_id
      case change
      when :body then draft.update!(body: "private text ")
      when :prefix then draft.update!(subject: "Aw: original subject")
      when :files then create(:draft_attachment, outgoing_draft: draft)
      when :recipient then recipients.to.replace([ "new@example.com" ])
      when :parent then parent.update!(message_id: "new@x")
      when :sender then sender.update!(name: "New name")
      end
      retry_send
      expect(draft.rfc_message_id).not_to eq(first)
      expect(OutgoingAttempt.distinct.count(:rfc_message_id)).to eq(2)
      expect(draft.last_send_error).to include("may have gone out")
    end
  end

  it "keeps a legacy id but never guesses the old content on explicit send" do
    draft.update!(rfc_message_id: "<old@x>", send_generation: 1)
    run_job
    expect(draft.rfc_message_id).not_to eq("<old@x>")
    expect(OutgoingAttempt.find_by!(rfc_message_id: "old@x").content).to be_nil
  end

  it "releases only the refused submission" do
    allow(Gmail::SendClient).to receive(:send_raw).and_raise(Gmail::PermanentError)
    run_job
    expect(OutgoingAttempt.count).to eq(0)
    expect(draft.rfc_message_id).to be_nil
    allow(Gmail::SendClient).to receive(:send_raw).and_raise(Gmail::UncertainError)
    retry_send
    first = draft.rfc_message_id
    draft.update!(body: "new")
    allow(Gmail::SendClient).to receive(:send_raw).and_raise(Gmail::PermanentError)
    retry_send
    expect(OutgoingAttempt.sole.rfc_message_id).to eq(MessageIdNormalizer.normalize(first))
    expect(draft.last_send_error).to include("may have gone out")
  end

  %w[log enforce].each do |mode|
    it "uses verified early proof in #{mode} when Gmail times out" do
      allow(Gmail::SendClient).to receive(:send_raw) do |_, raw|
        incoming(raw, mode)
        raise Gmail::UncertainError
      end
      run_job
      expect(draft).to have_attributes(status: "sent", sent_message_id: nil, last_send_error: nil)
      expect(OutgoingAttempt.sole.returned_at).to be_present
      expect(Message.pending).to be_empty
    end
  end

  it "never uses a return to finish an edited draft" do
    run_job
    draft.update!(body: "changed")
    incoming(submitted.first)
    expect(draft.reload).to be_idle
    expect(OutgoingAttempt.sole.returned_at).to be_present
  end

  it "checks the real author in log mode" do
    run_job
    incoming(submitted.first, dkim: "wrong.example")
    retry_send
    expect(submitted.size).to eq(1)
    expect(draft.last_send_error).to include("conflict")
  end

  it "settles an uncertain send on a late verified delivery" do
    run_job
    incoming(submitted.first)
    expect(draft.reload).to have_attributes(status: "sent", sent_message_id: nil, last_send_error: nil)
    expect(OutgoingAttempt.sole).to have_attributes(content: nil, send_digest: nil)
  end

  it "keeps evidence through account deletion until the return" do
    run_job
    allow_any_instance_of(Identity).to receive(:revoke_remotely)
    AccountDeletionService.new(user).call
    expect(OutgoingDraft.exists?(draft.id)).to be(false)
    expect(OutgoingAttempt.sole.content).to be_present
    incoming(submitted.first)
    expect(OutgoingDraft.exists?(draft.id)).to be(false)
    expect(OutgoingAttempt.sole.returned_at).to be_present
    expect(OutgoingAttempt.sole.content).to be_nil
  end

  it "does not retry a refused handover when the previous one returned meanwhile" do
    run_job
    expect(OAuth::TokenRefresher).not_to receive(:call)
    allow(Gmail::SendClient).to receive(:send_raw) do
      incoming(submitted.first)
      raise Gmail::UnauthorizedError
    end
    retry_send
    expect(draft).to be_sent
    expect(draft.sent_message_id).to be_nil
    expect(Message.pending).to be_empty
  end

  it "avoids both archived and reserved ids when allocating" do
    create(:message, message_id: "archived@x")
    OutgoingAttempt.create!(rfc_message_id: "reserved@x")
    allow(Outgoing::MessageBuilder).to receive(:new_message_id).and_return("<archived@x>", "<reserved@x>", "<free@x>")
    run_job
    expect(Mail.new(submitted.sole).message_id).to eq("free@x")
  end

  it "holds a stale send with an occupied id and no proof" do
    allow(Gmail::SendClient).to receive(:send_raw) do |_, raw|
      create(:message, message_id: Mail.new(raw).message_id)
      raise "interrupted"
    end
    expect { run_job }.to raise_error("interrupted")
    travel 21.minutes do
      ResetStaleSendingDraftsJob.perform_now
    end
    expect(draft.reload).to be_idle
    expect(draft.last_send_error).to include("conflict")
    expect(draft).to be_send_conflict
  end

  it "never treats an early exact id with a changed footer as another send's rewrite" do
    draft.update!(body: "A long enough message to match under the previous reading of mail.")
    allow(Gmail::SendClient).to receive(:send_raw)
    run_job
    pending = draft.sent_message
    other = draft.dup
    other.update!(status: "sending", sending_started_at: Time.current, sent_at: nil,
                  sent_message_id: nil, rfc_message_id: nil)
    allow(Gmail::SendClient).to receive(:send_raw) do |_, raw|
      incoming(raw + "footer")
    end
    described_class.perform_now(other.id, other.send_generation)
    expect(pending.reload).to be_pending
    expect(other.reload).to have_attributes(status: "sent", sent_message_id: nil)
    expect(OutgoingAttempt.where(draft_id: other.id).sole.returned_at).to be_nil
  end

  it "recovers a recorded acceptance after interrupted completion without sending again" do
    allow(Gmail::SendClient).to receive(:send_raw)
    allow(Message).to receive(:create!).and_raise("interrupted")
    expect { run_job }.to raise_error("interrupted")
    allow(Message).to receive(:create!).and_call_original
    accepted = OutgoingAttempt.sole.accepted_at
    travel 25.hours do
      ResetStaleSendingDraftsJob.perform_now
    end
    expect(draft.reload).to be_sent
    expect(draft.sent_message.sent_at).to eq(accepted)
    expect(draft.sent_message).to be_pending
    expect(Gmail::SendClient).to have_received(:send_raw).once
  end
end
