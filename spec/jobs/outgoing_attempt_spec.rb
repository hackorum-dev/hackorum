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

  def run_job(digest = recipients.digest)
    described_class.perform_now(draft.id, draft.reload.send_generation, digest)
    draft.reload
  end

  def retry_send(digest = recipients.digest)
    draft.update!(status: "sending", sending_started_at: Time.current, send_generation: draft.send_generation + 1)
    run_job(digest)
  end

  def incoming(raw, mode = "log", dkim: "example.com", failed: false)
    mark = list_mark(id: Mail.new(raw).message_id, dkim: dkim)
    client = @client ||= FakeImap.new
    client.deliver("INBOX", "X-Hackorum-List-Mark: #{mark}\r\n#{raw}")
    ImapIdleRunner.new(label: "INBOX", client: client, check: list_mail_check(mode)).run(max_cycles: 0)
    expect(ImapAttempt.unresolved.count).to eq(failed ? 1 : 0)
  end

  def split_delivery(id, date)
    raw = list_mail(id: id, from: sender.email, date: date.rfc2822,
      headers: "In-Reply-To: <parent@x>\r\nContent-Type: multipart/mixed; boundary=z",
      body: [ "--z", "Content-Type: text/plain", "", draft.body, "--z", "Content-Type: text/plain", "", "footer", "--z--" ].join("\r\n"))
      .sub("Subject: Hello", "Subject: #{draft.subject}")
    expect(Mail.new(raw).parts.map(&:decoded)).to eq([ draft.body, "footer" ])
    incoming(raw, "enforce")
  end

  it "compares all text of a multipart rewrite" do
    allow(Gmail::SendClient).to receive(:send_raw)
    run_job
    split_delivery("rewrite@x", draft.sent_at)
    expect([ draft.sent_message.reload.state, Message.where(message_id: "rewrite@x").where.not(id: draft.sent_message_id).count ]).to eq([ "pending", 1 ])
  end

  it "does not prove an uncertain handover from the first text part alone" do
    run_job
    split_delivery(Mail.new(submitted.first).message_id, Time.current)
    expect([ draft.reload.status, OutgoingAttempt.sole.returned_at.present? ]).to eq([ "idle", false ])
  end

  it "archives an empty Subject field on exact return" do
    allow(Gmail::SendClient).to receive(:send_raw) { |_, raw| submitted << raw }
    run_job
    raw = submitted.first.sub(/^Subject: [^\r\n]*/, "Subject: ")
    client = FakeImap.new
    client.deliver("INBOX", "X-Hackorum-List-Mark: #{list_mark(id: Mail.new(raw).message_id)}\r\n#{raw}")
    ImapIdleRunner.new(label: "INBOX", client: client, check: list_mail_check("enforce")).run(max_cycles: 0)
    expect([ ImapAttempt.unresolved.pluck(:reason), draft.sent_message.reload.state, draft.sent_message.subject ])
      .to eq([ [], "sent", "No title" ])
  end

  it "accepts proof after another import archived the ID without linking the draft" do
    run_job
    stored = EmailIngestor.new.ingest_raw(submitted.sole, mailing_list: list)
    expect(draft.reload).to be_send_conflict
    expect { incoming(submitted.sole) }.not_to change { stored.reload.attributes }
    expect(draft.reload).to have_attributes(status: "sent", sent_message_id: nil)
    expect(OutgoingAttempt.sole.returned_at).to be_present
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

  it "imports another reply next to an old pending one with 129 files" do
    allow(Gmail::SendClient).to receive(:send_raw)
    run_job
    OutgoingAttempt.delete_all
    row = { message_id: draft.sent_message_id, content_type: "text/plain", body: "eA==\n", created_at: Time.current, updated_at: Time.current }
    Attachment.insert_all!(Array.new(129) { |i| row.merge(file_name: "f#{i}.txt") })
    incoming(list_mail(id: "other@x", from: sender.email, headers: "In-Reply-To: <parent@x>", date: Time.current.rfc2822, body: "different"))
    expect(Message.exists?(message_id: "other@x")).to be(true)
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
    described_class.perform_now(other.id, other.send_generation, recipients.digest)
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

  let(:long_line) { "a" * 75 + " b c dd" }

  def wrapped
    submitted.first.sub(" b c dd", "\r\nb c\r\ndd")
  end

  def old_record
    attempt = OutgoingAttempt.sole
    attempt.update!(content: attempt.content.slice("subject", "files", "text", "blank"))
    attempt
  end

  it "proves an old exact delivery even after the draft grew over the file limit" do
    run_job
    attempt = old_record
    files = Array.new(129) { |i| { name: "f#{i}.txt", bytes: "x", content_type: "text/plain" } }
    expect(Drafts::AttachmentAdder.call(draft: draft, files: files)).to be_added
    incoming(submitted.sole)
    expect(attempt.reload.returned_at).to be_present
    expect(draft.reload).to be_idle
  end

  it "ignores an unusable draft of an old open competitor" do
    allow(Gmail::SendClient).to receive(:send_raw) { |_, raw| submitted << raw }
    run_job
    other_draft = create(:outgoing_draft, subject: "x", body: "y", status: "idle")
    files = Array.new(129) { |i| { name: "f#{i}.txt", bytes: "x", content_type: "text/plain" } }
    expect(Drafts::AttachmentAdder.call(draft: other_draft, files: files)).to be_added
    other = OutgoingAttempt.sole.dup
    other.update!(draft_id: other_draft.id, message_id: nil, rfc_message_id: "other@x", content: other.content.except("wrapping"))
    incoming(submitted.first.sub(Mail.new(submitted.first).message_id, "rewritten@x"))
    expect(draft.sent_message.reload.state).to eq("pending")
    expect(Message.exists?(message_id: "rewritten@x")).to be(true)
  end

  [ { body: "" }, { body: "eA==!" }, { file_name: "" } ].each do |damage|
    it "keeps old exact evidence with an unusable draft file #{damage}" do
      run_job
      attempt = old_record
      create(:draft_attachment, outgoing_draft: draft).update_columns(damage)
      expect(Outgoing::EchoContent.for_attempt(attempt)).to eq(attempt.content)
      incoming(submitted.sole)
      expect(attempt.reload.returned_at).to be_present
      expect(draft.reload).to be_idle
    end
  end

  [ "too many files", "blank body", "invalid base64", "blank name" ].each do |damage|
    it "recovers from a later linked draft after #{damage}" do
      draft.update!(body: long_line)
      run_job
      attempt = old_record
      message = create(:message, state: "sent", body: "delivered text")
      create(:outgoing_draft, subject: draft.subject, body: draft.body, sent_message_id: message.id)
      attempt.update!(message_id: message.id)
      if damage == "too many files"
        files = Array.new(129) { |i| { name: "f#{i}.txt", bytes: "x", content_type: "text/plain" } }
        expect(Drafts::AttachmentAdder.call(draft: draft, files: files)).to be_added
      else
        values = { "blank body" => { body: "" }, "invalid base64" => { body: "eA==!" }, "blank name" => { file_name: "" } }
        create(:draft_attachment, outgoing_draft: draft).update_columns(values.fetch(damage))
      end
      recovered = Outgoing::EchoContent.for_attempt(attempt)
      expect(recovered).to eq(attempt.content.merge("wrapping" => Outgoing::LineWrapping.evidence(long_line)))
    end
  end

  it "proves an old uncertain send from its idle draft" do
    draft.update!(body: long_line)
    run_job
    old_record
    incoming(wrapped)
    expect(draft.reload).to be_sent
  end

  it "recovers a wrapped return while the original draft is still sending" do
    draft.update!(body: long_line)
    allow(Gmail::SendClient).to receive(:send_raw) do |_, raw|
      submitted << raw
      attempt = old_record
      incoming(wrapped)
      expect(attempt.reload.returned_at).to be_present
      raise Gmail::UncertainError
    end
    run_job
    expect(draft.reload).to be_sent
  end

  it "does not derive proof from an edited body or from the delivery" do
    draft.update!(body: "different")
    run_job
    attempt = old_record
    draft.update!(body: long_line)
    incoming(submitted.first.sub("different", long_line.sub(" b", "\r\nb")))
    expect(attempt.reload.returned_at).to be_nil
    expect(draft.reload).to be_idle
  end

  it "proves the original attempt without completing a subject edit" do
    draft.update!(body: long_line)
    run_job
    attempt = old_record
    draft.update!(subject: "changed")
    incoming(wrapped)
    expect(attempt.reload.returned_at).to be_present
    expect(draft.reload).to be_idle
  end

  context "after pending insertion" do
    before { allow(Gmail::SendClient).to receive(:send_raw) { |_, raw| submitted << raw } }

    def rewritten(raw)
      raw.sub(Mail.new(raw).message_id, "rewritten@x")
    end

    [ "wrapped", "unrecoverable", "different" ].each do |kind|
      it "checks a #{kind} open competitor even for an exact text match" do
        draft.update!(body: long_line.sub(" b", "\nb"))
        run_job
        other = OutgoingAttempt.sole.dup
        content = Outgoing::EchoContent.submitted(submitted.first.sub("\r\nb c dd", " b c dd"), 0)
        content.delete("wrapping") if kind == "unrecoverable"
        content["subject"] = "different" if kind == "different"
        other.update!(draft_id: nil, message_id: nil, rfc_message_id: "other@x", content: content)
        incoming(rewritten(submitted.first))
        expect(draft.sent_message.reload.state).to eq(kind == "different" ? "sent" : "pending")
      end
    end

    it "recovers preflight evidence through a repaired message without trusting its body" do
      draft.update!(body: long_line)
      run_job
      attempt = old_record
      attempt.update!(draft_id: nil, returned_at: Time.current)
      msg = draft.sent_message
      msg.update_columns(state: "sent", body: long_line.sub(" b", "\nb"))
      mail = Mail.new(wrapped)
      actual = Outgoing::EchoContent.from_mail(mail, MailParts.new(mail))
      check = -> { Outgoing::EchoContent.differences(Outgoing::EchoContent.expected(msg), actual) }
      expect(check.call).to be_empty
      draft.delete
      expect(check.call).to eq([ :text ])
    end

    %w[log enforce].each do |mode|
      it "confirms a wrapped rewrite in #{mode} after draft deletion" do
        draft.update!(body: long_line)
        run_job
        msg = draft.sent_message
        old_record if mode == "log"
        draft.delete
        expect { incoming(rewritten(wrapped), mode) }.not_to change(Message, :count)
        expect(msg.reload).to have_attributes(state: "sent", message_id: "rewritten@x")
      end

      it "takes a changed subject and footer on an exact return in #{mode} once" do
        run_job
        msg = draft.sent_message
        old_time = msg.sent_at
        raw = submitted.first.sub("original subject", "delivered") + "\r\nfooter"
        expect { incoming(raw, mode) }.not_to change(Message, :count)
        expect(msg.reload).to have_attributes(state: "sent", subject: "Re: delivered", sent_at: old_time,
                                               body: MailParts.new(Mail.new(raw)).archive_body,
                                               created_at: Mail.new(raw).date.utc, mailing_lists: [ list ])
        expect(msg.mentioned_aliases.pluck(:email)).to include("other@example.com")
        expect(OutgoingAttempt.sole.returned_at).to be_present
        expect { incoming(raw.sub("footer", "second"), mode) }.not_to change { msg.reload.attributes }
      end

      it "matches a short rewrite after deletion in #{mode} and adopts merged siblings" do
        draft.update!(body: "ok")
        run_job
        msg = draft.sent_message
        allow_any_instance_of(Identity).to receive(:revoke_remotely)
        AccountDeletionService.new(user).call
        child, sibling = Array.new(2) { create(:message, reply_to_message_id: "rewritten@x") }
        merge = TopicMergeService.new(source_topic: child.topic, target_topic: sibling.topic, merged_by: create(:user, admin: true))
        expect(merge.call).to be_success
        2.times { incoming(rewritten(submitted.first), mode) }
        expect(msg.reload).to have_attributes(state: "sent", message_id: "rewritten@x")
        expect(child.reload).to have_attributes(reply_to_id: msg.id, topic_id: msg.topic_id)
        expect(sibling.reload).to have_attributes(reply_to_id: msg.id, topic_id: msg.topic_id)
      end

      it "leaves a pending id alone on an untrusted return in #{mode}" do
        run_job
        msg = draft.sent_message
        expect { incoming(submitted.first, mode, dkim: "wrong.example", failed: true) }
          .not_to change { [ msg.reload.attributes, msg.mailing_list_ids ] }
      end
    end

    it "preserves file ids and stores archive bytes, sizes and type parameters" do
      draft.update!(body: "  ")
      create(:draft_attachment, outgoing_draft: draft, file_name: "a.patch", content_type: "text/plain", content: "diff --git a/x b/x\r\n")
      run_job
      msg = draft.sent_message
      file = msg.attachments.sole
      raw = rewritten(submitted.first)
      parts = MailParts.new(Mail.new(raw))
      bytes = parts.decode(parts.files.sole.part, binary: true)
      incoming(raw)
      expect(msg.reload).to be_sent
      expect(file.reload).to have_attributes(content_type: parts.files.sole.type, decoded_body: bytes, byte_size: bytes.bytesize)
      expect(msg.body).to eq(parts.archive_body)
    end

    it "rejects changed file bytes even with the original id" do
      create(:draft_attachment, outgoing_draft: draft, file_name: "a.patch", content_type: "text/plain", content: "one")
      run_job
      raw = submitted.first
      mail = Mail.new(raw)
      mail.attachments.first.body = Base64.strict_encode64("two")
      incoming(mail.encoded, failed: true)
      expect(draft.sent_message.reload).to be_pending
    end

    %i[date parent sender list].each do |change|
      it "refuses an exact delivery with the wrong #{change}" do
        run_job
        raw = submitted.first
        case change
        when :date then raw = raw.sub(/^Date: .+$/, "Date: #{2.days.from_now.rfc2822}\r")
        when :parent then raw = raw.sub("In-Reply-To: <parent@x>", "In-Reply-To: <wrong@x>")
        when :sender then raw = raw.sub("alice@example.com", "other@example.com")
        when :list then list.update!(post_address: "different@example.org")
        end
        incoming(raw, failed: true)
        expect(draft.sent_message.reload).to be_pending
        expect(OutgoingAttempt.sole.returned_at).to be_nil
      end
    end

    it "rolls back the confirmation and the attempt together, and checks proof again on retry" do
      run_job
      msg = draft.sent_message
      allow(TopicLinks).to receive(:sync_mentions!).and_raise("interrupted")
      incoming(submitted.first, failed: true)
      expect(msg.reload).to be_pending
      expect(OutgoingAttempt.sole.returned_at).to be_nil
      expect(msg.mailing_lists).to be_empty
      allow(TopicLinks).to receive(:sync_mentions!).and_call_original
      id = ImapAttempt.unresolved.sole.id
      invalid = ListMail::Check.new(mode: "log", keys: [ "other" ])
      expect(ImapIdleRunner.new(label: "INBOX", client: @client, check: invalid).retry_mail(id)).to eq(:failed)
      expect(msg.reload).to be_pending
      expect(ImapIdleRunner.new(label: "INBOX", client: @client, check: list_mail_check("log")).retry_mail(id)).to eq(:import)
      expect(msg.reload).to be_sent
      expect(ImapAttempt.unresolved).to be_empty
    end

    it "retains only the reservation after the preflight window" do
      run_job
      incoming(submitted.first)
      expect(OutgoingAttempt.sole.content).to be_present
      travel 31.days do
        ResetStaleSendingDraftsJob.perform_now
        expect(OutgoingAttempt.sole.content).to be_nil
        expect(OutgoingAttempt.sole.rfc_message_id).to eq(Mail.new(submitted.first).message_id)
      end
    end

    it "rejects a second spelling of an occupied id" do
      run_job
      duplicate = create(:message, message_id: Mail.new(submitted.first).message_id)
      incoming(submitted.first, failed: true)
      expect(draft.sent_message.reload).to be_pending
      expect(duplicate.reload.mailing_lists).to be_empty
    end

    it "reports an unmatched copy once and still confirms after acknowledgement" do
      run_job
      msg = draft.sent_message
      raw = rewritten(submitted.first) + "footer"
      2.times { incoming(raw) }
      expect(MailEchoReport.sole).to have_attributes(message_id: msg.id, candidate_id: Message.find_by!(message_id: "rewritten@x").id)
      MailEchoAcknowledgement.create!(message_id: msg.id, admin_id: create(:user, admin: true).id)
      incoming(raw.sub("rewritten@x", "different@x"))
      expect(MailEchoReport.count).to eq(1)
      incoming(submitted.first)
      expect(msg.reload).to be_sent
      expect(MailEchoReport.outstanding).to be_empty
    end

    %i[footer subject].each do |change|
      it "imports a rewrite with a different #{change} separately" do
        draft.update!(body: "A long enough message to match under the previous reading of mail.")
        run_job
        raw = rewritten(submitted.first)
        incoming(change == :footer ? raw + "footer" : raw.sub("original subject", "other"))
        expect(draft.sent_message.reload).to be_pending
        expect(Message.find_by!(message_id: "rewritten@x")).to be_sent
      end
    end

    %i[before after discarded different].each do |order|
      it "counts matching original ids once per send (#{order})" do
        run_job
        first = draft.sent_message
        other = draft.dup
        other.body = "other" if order == :different
        other.update!(status: "sending", sending_started_at: Time.current, sent_at: nil,
                      sent_message_id: nil, rfc_message_id: nil)
        allow(Gmail::SendClient).to receive(:send_raw) do |_, raw|
          submitted << raw
          incoming(rewritten(raw)) if order == :before
          raise Gmail::UncertainError if order == :discarded
        end
        described_class.perform_now(other.id, other.send_generation, recipients.digest)
        other.reload
        other.destroy! if order == :discarded
        incoming(rewritten(submitted.first)) unless order == :before
        expect(first.reload.pending?).to eq(order != :different)
        expect(other.sent_message.reload).to be_pending if other.sent_message
      end
    end
  end

  it "reports a rewritten return that beat completion" do
    allow(Gmail::SendClient).to receive(:send_raw) do |_, raw|
      submitted << raw.sub(Mail.new(raw).message_id, "early@x")
      incoming(submitted.last, "enforce")
    end
    run_job
    msg = draft.sent_message
    copy = Message.find_by!(message_id: "early@x")
    expect(msg).to be_pending
    expect([ copy.sender.email, copy.reply_to_message_id ]).to eq([ msg.sender.email, msg.reply_to_message_id ])
    expect(copy.created_at).to be_within(24.hours).of(msg.sent_at)
    before = MailEchoReport.alert_ids
    incoming(submitted.last, "enforce")
    expect([ before, MailEchoReport.alert_ids, MailEchoReport.pluck(:message_id, :candidate_id) ])
      .to eq([ [ msg.id ], [ msg.id ], [ [ msg.id, copy.id ] ] ])
  end

  describe "recovery and draft_digest lifecycle" do
    before do
      allow(Rails.env).to receive(:production?).and_return(true)
      allow(Outgoing::RecipientResolver).to receive(:for).and_call_original
      list.update!(identifier: "pgsql-hackers")
    end

    def prod_digest
      Outgoing::RecipientResolver.for(draft.reload).digest
    end

    it "recovers an accepted unedited draft via ResetStaleSendingDraftsJob even after parent loses post_address" do
      allow(Gmail::SendClient).to receive(:send_raw)
      allow(Message).to receive(:create!).and_raise("interrupted")
      expect { run_job(prod_digest) }.to raise_error("interrupted")

      allow(Message).to receive(:create!).and_call_original
      recorded = OutgoingAttempt.sole.recipients
      expected_id = draft.reload.rfc_message_id
      expect(expected_id).to start_with("<").and end_with(">")
      list.update!(post_address: nil)

      travel 25.minutes do
        ResetStaleSendingDraftsJob.perform_now
      end

      expect(draft.reload).to be_sent
      expect(draft.sent_message).to be_pending
      expect(draft.sent_message.message_id).to eq(expected_id)
      expect(draft.sent_message.sent_to_address).to eq(recorded.join(", "))
      expect(Gmail::SendClient).to have_received(:send_raw).once
    end

    it "recovers an accepted unedited draft via send_draft even when parent gains a list and sender_alias_for would change" do
      allow(Gmail::SendClient).to receive(:send_raw)
      allow(Message).to receive(:create!).and_raise("interrupted")
      expect { run_job(prod_digest) }.to raise_error("interrupted")

      allow(Message).to receive(:create!).and_call_original
      recorded = OutgoingAttempt.sole.recipients
      expected_id = draft.reload.rfc_message_id
      bugs = create(:mailing_list, identifier: "pgsql-bugs", post_address: "pgsql-bugs@lists.postgresql.org")
      parent.mailing_lists << bugs
      new_primary = create(:alias, user: user, person: user.person, email: identity.email, name: "Alice Primary")
      user.person.update!(default_alias: new_primary)
      expect(user.reload.sender_alias_for(identity.email).name).to eq("Alice Primary")

      described_class.perform_now(draft.id, draft.send_generation, nil)

      expect(draft.reload).to be_sent
      expect(draft.sender_alias_id).to eq(sender.id)
      expect(draft.sent_message.message_id).to eq(expected_id)
      expect(draft.sent_message.sent_to_address).to eq(recorded.join(", "))
      expect(Gmail::SendClient).to have_received(:send_raw).once
    end

    it "completes an idle unedited draft on slow Gmail answer even after parent loses post_address" do
      digest = prod_digest
      expect(Gmail::SendClient).to receive(:send_raw).once do
        described_class.reopen(draft.reload, "Send was stuck.")
        expect(draft.reload).to be_idle
        list.update!(post_address: nil)
        { "id" => "g" }
      end

      run_job(digest)

      expect(draft.reload).to be_sent
      expect(draft.sent_message).to be_pending
      expect(draft.sent_message.message_id).to start_with("<").and end_with(">")
      expect(draft.sent_message.sent_to_address).to include(list.post_address_before_last_save || "pgsql-hackers@lists.postgresql.org")
    end

    [ false, true ].each do |with_accepted|
      it "finishes an unedited draft without a link when returned_at #{with_accepted ? 'and accepted_at are' : 'alone is'} set and parent lists break" do
        allow(Gmail::SendClient).to receive(:send_raw) do |_, raw|
          submitted << raw
          incoming(raw, "enforce")
          raise "interrupted"
        end
        expect { run_job(prod_digest) }.to raise_error("interrupted")
        attempt = OutgoingAttempt.sole
        attempt.update_columns(accepted_at: Time.current) if with_accepted
        expect(attempt.reload.returned_at).to be_present
        expect(attempt.recipients).to be_nil

        list.update!(post_address: nil)
        travel 25.minutes do
          ResetStaleSendingDraftsJob.perform_now
        end

        expect(draft.reload).to have_attributes(status: "sent", sent_message_id: nil, last_send_error: nil)
        expect(attempt.reload).to have_attributes(send_digest: nil, draft_digest: nil)
        expect(Gmail::SendClient).to have_received(:send_raw).once
      end
    end

    it "finishes an idle unedited draft on late return even after parent loses postable lists" do
      run_job(prod_digest)
      parent.mailing_lists.clear
      incoming(submitted.first, "enforce")

      expect(draft.reload).to have_attributes(status: "sent", sent_message_id: nil, last_send_error: nil)
      expect(OutgoingAttempt.sole).to have_attributes(send_digest: nil, draft_digest: nil)
    end

    it "does not complete an edited draft from an earlier acceptance and allocates a fresh Message-ID on send" do
      allow(Gmail::SendClient).to receive(:send_raw) do |_, raw|
        submitted << raw
        raise "interrupted"
      end
      expect { run_job(prod_digest) }.to raise_error("interrupted")
      attempt = OutgoingAttempt.sole
      attempt.update_columns(accepted_at: Time.current)
      first_id = draft.reload.rfc_message_id

      draft.update!(status: "idle", sending_started_at: nil, body: "edited text")
      allow(Gmail::SendClient).to receive(:send_raw) { |_, raw| submitted << raw }
      retry_send(prod_digest)

      expect(draft.reload).to be_sent
      expect(draft.rfc_message_id).not_to eq(first_id)
      expect(draft.sent_message.body).to eq("edited text")
      expect(OutgoingAttempt.distinct.count(:rfc_message_id)).to eq(2)
    end

    it "falls back conservatively to IN_DOUBT for a legacy attempt without draft_digest when recipients change" do
      allow(Gmail::SendClient).to receive(:send_raw)
      allow(Message).to receive(:create!).and_raise("interrupted")
      expect { run_job(prod_digest) }.to raise_error("interrupted")

      allow(Message).to receive(:create!).and_call_original
      OutgoingAttempt.sole.update_columns(draft_digest: nil)
      list.update!(post_address: nil)

      travel 25.minutes do
        ResetStaleSendingDraftsJob.perform_now
      end

      expect(draft.reload).to be_idle
      expect(draft.last_send_error).to end_with(described_class::IN_DOUBT)
      expect(draft.rfc_message_id).to be_present
      expect(Message.pending).to be_empty
    end

    it "preserves both digests on settlement while draft is active and clears both on finish or draft deletion" do
      allow(Gmail::SendClient).to receive(:send_raw) do |_, raw|
        submitted << raw
        incoming(raw, "enforce")
        raise "interrupted"
      end
      expect { run_job(prod_digest) }.to raise_error("interrupted")
      attempt = OutgoingAttempt.sole
      expect(attempt.returned_at).to be_present
      expect(attempt.send_digest).to be_present
      expect(attempt.draft_digest).to be_present

      OutgoingAttempt.clear_old_evidence!
      expect(attempt.reload.send_digest).to be_present
      expect(attempt.draft_digest).to be_present

      draft.finish_send!
      expect(attempt.reload).to have_attributes(send_digest: nil, draft_digest: nil)

      attempt.update_columns(draft_digest: "orphan-digest")
      OutgoingAttempt.clear_old_evidence!
      expect(attempt.reload.draft_digest).to be_nil

      other_parent = create(:message, topic: parent.topic, message_id: "<p2@x>", mailing_lists: [ list ])
      other_draft = create(:outgoing_draft, user: user, identity: identity, sender_alias: sender,
                           reply_to_message: other_parent, topic: parent.topic,
                           subject: "Re: second", body: "second body", status: "sending", sending_started_at: Time.current)
      other_msg = create(:message, topic: parent.topic, state: Message::STATE_SENT, sent_at: 1.day.ago)
      other_attempt = OutgoingAttempt.create!(
        rfc_message_id: "reserved-del@x", draft_id: other_draft.id, message_id: other_msg.id,
        send_digest: "s", draft_digest: "d", content: { "text" => "h" }, returned_at: Time.current
      )
      other_draft.destroy!
      OutgoingAttempt.clear_old_evidence!
      expect(other_attempt.reload).to have_attributes(
        rfc_message_id: "reserved-del@x", send_digest: nil, draft_digest: nil, content: { "text" => "h" }
      )
    end

    it "confirms a multi-list send on the first verified echo and adds only the missing list on the second" do
      bugs = create(:mailing_list, identifier: "pgsql-bugs", email: "pgsql-bugs@lists.postgresql.org",
                    post_address: "pgsql-bugs@lists.postgresql.org")
      parent.topic.mailing_lists << bugs
      parent.mailing_lists << bugs
      allow(Gmail::SendClient).to receive(:send_raw) { |_, raw| submitted << raw }

      run_job(prod_digest)

      pending_msg = draft.sent_message
      expect(pending_msg).to be_pending
      expect(pending_msg.sent_to_address).to include(bugs.post_address, list.post_address)
      expect(OutgoingAttempt.sole.recipients).to include(bugs.post_address, list.post_address)

      raw = submitted.sole
      msg_id = Mail.new(raw).message_id
      client = FakeImap.new
      client.deliver("INBOX", "X-Hackorum-List-Mark: #{list_mark(list: 'pgsql-bugs', id: msg_id)}\r\n#{raw}")
      ImapIdleRunner.new(label: "INBOX", client: client, check: list_mail_check("enforce")).run(max_cycles: 0)
      expect(ImapAttempt.unresolved).to be_empty
      expect(pending_msg.reload).to be_sent
      expect(pending_msg.mailing_lists).to contain_exactly(bugs)

      expect {
        client.deliver("INBOX", "X-Hackorum-List-Mark: #{list_mark(list: 'pgsql-hackers', id: msg_id)}\r\n#{raw}")
        ImapIdleRunner.new(label: "INBOX", client: client, check: list_mail_check("enforce")).run(max_cycles: 0)
      }.not_to change(Message, :count)
      expect(ImapAttempt.unresolved).to be_empty
      expect(pending_msg.reload.mailing_lists).to contain_exactly(bugs, list)
    end
  end
end
