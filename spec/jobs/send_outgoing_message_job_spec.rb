require 'rails_helper'

RSpec.describe SendOutgoingMessageJob do
  include ActiveJob::TestHelper

  let(:user)     { create(:user) }
  let(:identity) { create(:identity, user: user, email: 'a@b',
                          refresh_token: 'r', access_token: 'at',
                          access_token_expires_at: 1.hour.from_now) }
  let(:sender)   { create(:alias, user: user, name: 'Alice', email: 'a@b') }
  let(:list)     { create(:mailing_list, post_address: 'list@example.com') }
  let(:topic)    { create(:topic, mailing_lists: [ list ]) }
  let(:parent)   { create(:message, topic: topic, message_id: '<parent@x>') }
  let(:draft) {
    create(:outgoing_draft,
           user: user, topic: topic, reply_to_message: parent,
           sender_alias: sender, identity: identity,
           subject: 'Re: hi', body: 'hello',
           status: 'sending', sending_started_at: 1.second.ago)
  }

  let(:builder_result) {
    Outgoing::MessageBuilder::Result.new(
      encoded: "raw-encoded", message_id: "<m@x>",
      subject: "Re: hi", recipient: "to@x")
  }

  let!(:enrollment) { create(:user_feature, user: user, feature: 'email_sending') }

  before do
    allow(Outgoing::MessageBuilder).to receive(:build).with(draft).and_return(builder_result)
  end

  it "handles a 503 whose gzip body cannot be decoded" do
    require "stringio"
    http = double("http")
    allow(Net::HTTP).to receive(:start).and_yield(http)
    expect(http).to receive(:request).once do |req|
      wire = "HTTP/1.1 503 Service Unavailable\r\nContent-Encoding: gzip\r\nContent-Length: 4\r\n\r\ndown"
      io = Net::BufferedIO.new(StringIO.new(wire.b))
      res = Net::HTTPResponse.read_new(io)
      res.decode_content = req.decode_content
      res.reading_body(io, req.response_body_permitted?) {}
      res
    end
    expect { described_class.perform_now(draft.id) }.not_to have_enqueued_job(described_class)
    expect(draft.reload.sending_started_at).to be_nil
    expect(draft).to be_idle
    expect(draft.rfc_message_id).to eq(builder_result.message_id)
    expect(draft.last_send_error).to include(described_class::IN_DOUBT)
  end

  it 'reports no send after a 429 followed by a 403' do
    http = double('Net::HTTP')
    allow(Net::HTTP).to receive(:start).and_yield(http)
    expect(http).to receive(:request).twice.and_return(double(code: '429', body: ''), double(code: '403', body: ''))

    perform_enqueued_jobs { described_class.perform_later(draft.id) }

    expect(draft.reload.rfc_message_id).to be_nil
    expect(draft.last_send_error).to end_with(described_class::NOT_SENT)
  end

  it 'keeps earlier uncertainty after repeated rate limits' do
    draft.update_columns(rfc_message_id: builder_result.message_id)
    http = double('Net::HTTP')
    allow(Net::HTTP).to receive(:start).and_yield(http)
    expect(http).to receive(:request).exactly(5).times.and_return(double(code: '429', body: ''))

    perform_enqueued_jobs { described_class.perform_later(draft.id) }

    expect(draft.reload.rfc_message_id).to eq(builder_result.message_id)
    expect(draft.last_send_error).to end_with(described_class::IN_DOUBT)
  end

  it 'copies draft attachments onto the pending message' do
    create(:draft_attachment, outgoing_draft: draft, file_name: 'fix.patch',
           content_type: 'text/x-diff', content: "diff --git a/x b/x\n+ok\n")
    allow(Gmail::SendClient).to receive(:send_raw).and_return({ "id" => "g" })

    described_class.new.perform(draft.id)

    msg = Message.find_by!(message_id: '<m@x>')
    expect(msg.attachments.map { |a| [ a.file_name, a.content_type, a.decoded_body ] })
      .to eq([ [ 'fix.patch', 'text/x-diff', "diff --git a/x b/x\n+ok\n" ] ])
    expect(topic.reload.has_attachments).to be true
    expect(draft.reload.draft_attachments.count).to eq(1)
  end

  it 'creates a pending message, marks the draft sent, stars and reads the topic', :aggregate_failures do
    allow(Gmail::SendClient).to receive(:send_raw).and_return({ "id" => "g" })

    expect {
      described_class.new.perform(draft.id)
    }.to change(Message, :count).by(1)
     .and change(OutgoingDraft, :count).by(0)

    msg = Message.where(message_id: '<m@x>').first
    expect(msg).to be_present
    expect(msg.state).to eq(Message::STATE_PENDING)
    expect(msg.sent_to_address).to eq('to@x')
    expect(msg.sent_via_identity_id).to eq(identity.id)
    expect(msg.subject).to eq('Re: hi')
    expect(msg.body).to eq('hello')
    expect(msg.sender_id).to eq(sender.id)
    expect(msg.sender_person_id).to eq(sender.person_id)
    expect(msg.reply_to_id).to eq(parent.id)
    expect(msg.reply_to_message_id).to eq(parent.message_id)

    draft.reload
    expect(draft).to be_sent
    expect(draft.sent_message_id).to eq(msg.id)
    expect(draft.sent_at).to be_within(5.seconds).of(Time.current)
    expect(draft.last_send_error).to be_nil

    expect(TopicStar.exists?(user: user, topic: topic)).to be true
    expect(MessageReadRange.covering?(user: user, topic: topic, message_id: msg.id)).to be true
    expect(ThreadAwareness.covering?(user: user, topic: topic, message_id: msg.id)).to be true
  end

  it 'corrects a Noname sender_alias to the named one before send' do
    noname = create(:alias, user: user, email: 'a@b', name: 'Noname', sender_count: 0)
    draft.update_columns(sender_alias_id: noname.id)
    allow(Outgoing::MessageBuilder).to receive(:build).and_return(builder_result)
    allow(Gmail::SendClient).to receive(:send_raw).and_return({ "id" => "g" })

    described_class.new.perform(draft.id)

    draft.reload
    expect(draft.sender_alias_id).to eq(sender.id)
    msg = Message.where(message_id: '<m@x>').first
    expect(msg.sender_id).to eq(sender.id)
  end

  it 'no-ops if the draft is already sent' do
    draft.update_columns(status: 'sent', sent_at: 1.minute.ago)
    expect(Gmail::SendClient).not_to receive(:send_raw)
    described_class.new.perform(draft.id)
  end

  it 'on PermanentError persists the error, resets to idle, drops the message id, keeps attachments', :aggregate_failures do
    create(:draft_attachment, outgoing_draft: draft)
    allow(Gmail::SendClient).to receive(:send_raw).and_raise(Gmail::PermanentError, 'bad request')
    expect {
      expect { described_class.new.perform(draft.id) }.not_to change(Attachment, :count)
    }.not_to change(Message, :count)
    draft.reload
    expect(draft).to be_idle
    expect(draft.sending_started_at).to be_nil
    expect(draft.last_send_error).to eq("#{described_class::NOT_ACCEPTED} #{described_class::NOT_SENT}")
    expect(draft.rfc_message_id).to be_nil
    expect(draft.draft_attachments.count).to eq(1)
  end

  it 'does NOT revoke identity tokens on ScopeError (insufficient scope)' do
    allow(Gmail::SendClient).to receive(:send_raw)
      .and_raise(Gmail::ScopeError, 'insufficient authentication scopes')
    described_class.new.perform(draft.id)
    identity.reload
    expect(identity.send_revoked_at).to be_nil
    expect(identity.refresh_token).to eq('r')
    expect(identity.access_token).to eq('at')
    draft.reload
    expect(draft).to be_idle
    expect(draft.last_send_error).to eq("#{described_class::MISSING_SCOPE} #{described_class::NOT_SENT}")
  end

  [ Gmail::PermanentError, Gmail::ScopeError, Gmail::UnauthorizedError ].each do |refusal|
    it "keeps the message id and the doubt when #{refusal} follows an uncertain send" do
      allow(Gmail::SendClient).to receive(:send_raw).and_raise(Gmail::UncertainError, 'down')
      described_class.new.perform(draft.id)
      first = draft.reload.rfc_message_id
      expect(first).to be_present
      draft.update!(status: 'sending')
      allow(Gmail::SendClient).to receive(:send_raw).and_raise(refusal, 'no')
      allow(OAuth::TokenRefresher).to receive(:call) { |login| login.update!(access_token: 'new') }
      described_class.new.perform(draft.id)
      expect(draft.reload).to be_idle
      expect(draft.rfc_message_id).to eq(first)
      expect(draft.last_send_error).to end_with(described_class::IN_DOUBT)
      expect(draft.last_send_error).not_to include(described_class::NOT_SENT)
    end
  end

  it 'records the id before handover and releases it on a definite failure' do
    expect(Gmail::SendClient).to receive(:send_raw) do
      expect(draft.reload.rfc_message_id).to eq(builder_result.message_id)
      raise Gmail::TransientError, 'down'
    end
    expect { described_class.new.perform(draft.id) }.to raise_error(Gmail::TransientError)
    expect(draft.reload.rfc_message_id).to be_nil
  end

  it 'does not retry an uncertain send, keeps the message id' do
    allow(Gmail::SendClient).to receive(:send_raw).and_raise(Gmail::UncertainError, 'reset')
    expect {
      described_class.new.perform(draft.id)
    }.not_to change(Message, :count)
    draft.reload
    expect(draft).to be_idle
    expect(draft.last_send_error).to include('may have gone out')
    expect(draft.rfc_message_id).to be_present
  end

  it 'leaves a 503 from the send endpoint for the user to check' do
    http = double('Net::HTTP')
    allow(Net::HTTP).to receive(:start).and_yield(http)
    expect(http).to receive(:request).once.and_return(double(code: '503', body: 'down'))

    expect { described_class.perform_now(draft.id) }.not_to have_enqueued_job(described_class)
    expect(draft.reload).to be_idle
    expect(draft.rfc_message_id).to eq(builder_result.message_id)
    expect(draft.last_send_error).to include(described_class::IN_DOUBT)
  end

  it 'lets TransientError propagate so ActiveJob can retry' do
    allow(Gmail::SendClient).to receive(:send_raw).and_raise(Gmail::TransientError, 'down')
    expect {
      expect { described_class.new.perform(draft.id) }.to raise_error(Gmail::TransientError)
    }.not_to change(Message, :count)
  end

  it 'no-ops if the draft was destroyed' do
    id = draft.id
    draft.destroy!
    expect(Gmail::SendClient).not_to receive(:send_raw)
    expect { described_class.new.perform(id) }.not_to raise_error
  end

  describe 'conditions and tokens' do
    # the block runs while google "answers"
    def token_answer(code, body, &meanwhile)
      allow(OAuth::GoogleHttp).to receive(:post_form) do |_url, params|
        meanwhile&.call(params)
        double('Net::HTTPResponse', code: code.to_s, body: body.to_json)
      end
    end

    # as another process does it: the query cache of this one does not notice
    def elsewhere(sql)
      ActiveRecord::Base.connection.raw_connection.exec(sql)
    end

    def stored = Identity.find(identity.id)
    def perform = described_class.new.perform(draft.id)

    before do
      stub_const('ENV', ENV.to_h.merge('GOOGLE_CLIENT_ID' => 'id', 'GOOGLE_CLIENT_SECRET' => 'secret'))
      allow(Gmail::SendClient).to receive(:send_raw).and_return({ "id" => "g" })
      allow(OAuth::GoogleHttp).to receive(:post_form)
    end

    def expect_not_sent(message)
      expect(Gmail::SendClient).not_to have_received(:send_raw)
      expect(Message.where(message_id: '<m@x>')).to be_empty
      expect(draft.reload).to have_attributes(status: 'idle', sending_started_at: nil)
      expect(draft.last_send_error).to include(message)
      expect(draft.last_send_error).to end_with(described_class::NOT_SENT)
      expect(draft.rfc_message_id).to be_nil
    end

    it 'does not ask google without the feature, the grant stays' do
      identity.update!(access_token_expires_at: 1.minute.ago)
      enrollment.destroy!

      perform

      expect_not_sent('may not send mail')
      expect(OAuth::GoogleHttp).not_to have_received(:post_form)
      expect(stored.refresh_token).to eq('r')
    end

    it 'does not send with an authorization for another address' do
      identity.drop_grant!
      create(:identity, user: user, email: 'other@b', refresh_token: 'r', access_token: 'x', access_token_expires_at: 1.hour.from_now)

      perform

      expect_not_sent('Sending from a@b is not authorized')
      expect(OAuth::GoogleHttp).not_to have_received(:post_form)
    end

    it 'sends with another login for the same address and records it' do
      draft
      identity.drop_grant!
      again = create(:identity, user: user, email: ' A@B', refresh_token: 'r', access_token: 'new', access_token_expires_at: 1.hour.from_now)

      perform

      expect(draft.reload).to be_sent
      expect(Message.find_by!(message_id: '<m@x>').sent_via_identity_id).to eq(again.id)
    end

    it 'keeps the sent mail when the login is disconnected while gmail answers' do
      draft
      allow(Gmail::SendClient).to receive(:send_raw) { elsewhere("DELETE FROM identities") }

      ActiveRecord::Base.cache { perform }

      expect(draft.reload).to be_sent
      expect(Message.find_by!(message_id: '<m@x>').sent_via_identity_id).to be_nil
    end

    it 'does not send when the feature is taken away while google answers' do
      identity.update!(access_token: nil)
      token_answer(200, { access_token: 'new', expires_in: 3600 }) { elsewhere("DELETE FROM user_features") }

      ActiveRecord::Base.cache { perform }

      expect_not_sent('may not send mail')
    end

    it 'does not send when the user revokes while google answers' do
      identity.update!(access_token: nil)
      token_answer(200, { access_token: 'new', expires_in: 3600 }) do
        elsewhere("UPDATE identities SET refresh_token = NULL, send_revoked_at = now()")
      end

      ActiveRecord::Base.cache { perform }

      expect_not_sent('Sending from a@b is not authorized')
      expect(stored.access_token).to be_nil
    end

    it 'sends with the new authorization when a late invalid_grant is for the old one' do
      identity.update!(access_token: nil)
      token_answer(400, { error: 'invalid_grant' }) do
        stored.update!(refresh_token: 'r2', access_token: 'a2', access_token_expires_at: 1.hour.from_now)
      end

      perform

      expect(draft.reload).to be_sent
      expect(Gmail::SendClient).to have_received(:send_raw).with(have_attributes(access_token: 'a2'), anything)
      expect(stored.refresh_token).to eq('r2')
    end

    it 'deletes the grant on invalid_grant' do
      identity.update!(access_token: nil)
      token_answer(400, { error: 'invalid_grant', error_description: 'Bad Request' })

      perform

      expect_not_sent(described_class::REVOKED)
      expect(stored.refresh_token).to be_nil
    end

    it 'keeps the grant on another refusal, the answer is only in the log' do
      identity.update!(access_token: nil)
      token_answer(401, { error: 'invalid_client' })
      allow(Rails.logger).to receive(:error)

      perform

      expect_not_sent(described_class::REFUSED)
      expect(draft.last_send_error).not_to include('invalid_client')
      expect(Rails.logger).to have_received(:error).with(/invalid_client/)
      expect(stored.refresh_token).to eq('r')
    end

    it 'deletes tokens that can not be decrypted' do
      draft
      elsewhere("UPDATE identities SET refresh_token = 'broken', access_token = 'broken'")

      perform

      expect_not_sent(described_class::UNREADABLE)
      expect(stored.refresh_token).to be_nil
    end

    it 'asks for a new access token when gmail refuses a fresh one, and sends once more' do
      used = []
      allow(Gmail::SendClient).to receive(:send_raw) do |login, _raw|
        used << login.access_token
        raise Gmail::UnauthorizedError, 'expired' if used.one?
      end
      token_answer(200, { access_token: 'new', expires_in: 3600 })

      perform

      expect(used).to eq(%w[at new])
      expect(draft.reload).to be_sent
    end

    it 'keeps the grant when gmail refuses the new access token too' do
      allow(Gmail::SendClient).to receive(:send_raw).and_raise(Gmail::UnauthorizedError, 'expired')
      token_answer(200, { access_token: 'new', expires_in: 3600 })

      perform

      expect(Gmail::SendClient).to have_received(:send_raw).twice
      expect(draft.reload).to have_attributes(status: 'idle', rfc_message_id: nil,
                                              last_send_error: "#{described_class::UNAUTHORIZED} #{described_class::NOT_SENT}")
      expect(stored).to have_attributes(refresh_token: 'r', access_token: 'new', send_revoked_at: nil)
    end

    it 'deletes the grant when the token request after a 401 says invalid_grant' do
      allow(Gmail::SendClient).to receive(:send_raw).and_raise(Gmail::UnauthorizedError, 'expired')
      token_answer(400, { error: 'invalid_grant' })

      perform

      expect(Gmail::SendClient).to have_received(:send_raw).once
      expect(draft.reload.last_send_error).to eq("#{described_class::REVOKED} #{described_class::NOT_SENT}")
      expect(stored.refresh_token).to be_nil
    end

    it 'does not send again after a 401 when the feature is gone' do
      allow(Gmail::SendClient).to receive(:send_raw) do
        enrollment.destroy!
        raise Gmail::UnauthorizedError, 'expired'
      end

      perform

      expect(Gmail::SendClient).to have_received(:send_raw).once
      expect(OAuth::GoogleHttp).not_to have_received(:post_form)
      expect(draft.reload.last_send_error).to include('may not send mail')
    end

    it 'opens the draft again after exhausting retries without a possible send' do
      allow(Gmail::SendClient).to receive(:send_raw).and_raise(Gmail::TransientError, 'down')

      perform_enqueued_jobs { described_class.perform_later(draft.id) }

      expect(Gmail::SendClient).to have_received(:send_raw).exactly(5).times
      expect(draft.reload).to have_attributes(status: 'idle', sending_started_at: nil,
                                              last_send_error: "#{described_class::GAVE_UP} #{described_class::NOT_SENT}")
      expect(draft.rfc_message_id).to be_nil
      expect(stored.refresh_token).to eq('r')
    end

    it 'says that nothing was sent when no attempt got an access token' do
      identity.update!(access_token: nil)
      token_answer(503, {})

      perform_enqueued_jobs { described_class.perform_later(draft.id) }

      expect(OAuth::GoogleHttp).to have_received(:post_form).exactly(5).times
      expect_not_sent(described_class::GAVE_UP)
    end

    it 'keeps the doubt of an earlier attempt when the conditions are gone' do
      draft.update_columns(rfc_message_id: '<old@x>')
      enrollment.destroy!

      perform

      expect(draft.reload.last_send_error).to include('may not send mail').and end_with(described_class::IN_DOUBT)
      expect(draft.rfc_message_id).to eq('<old@x>')
    end

    it 'does not send when a login with unreadable tokens is deleted meanwhile' do
      other = create(:identity, user: user, email: 'other@b', refresh_token: nil)
      draft.update_columns(identity_id: other.id)
      elsewhere("UPDATE identities SET refresh_token = 'broken', access_token = 'broken' WHERE id = #{identity.id}")
      allow(OAuth::TokenRefresher).to receive(:fresh?).and_wrap_original do |original, login|
        elsewhere("DELETE FROM identities WHERE id = #{login.id}")
        original.call(login)
      end

      perform

      expect_not_sent('Sending from a@b is not authorized')
    end
  end

  describe 'feed events' do
    before { allow(Gmail::SendClient).to receive(:send_raw).and_return({ "id" => "g" }) }

    it 'records the pending message once, and its patchset' do
      create(:draft_attachment, outgoing_draft: draft, file_name: 'fix.patch',
             content_type: 'text/x-diff', content: "diff --git a/x b/x\n+ok\n")

      described_class.new.perform(draft.id)

      msg = Message.find_by!(message_id: '<m@x>')
      events = FeedEvent.where(message_id: msg.id).order(:id)
      expect(events.pluck(:event_type)).to eq(%w[message.received patchset.posted])
      expect(events.pluck(:author_person_id).uniq).to eq([ sender.person_id ])
      expect(events.first.occurred_at).to eq(msg.created_at)
    end

    context 'when the list echo arrives' do
      let(:builder_result) {
        Outgoing::MessageBuilder::Result.new(
          encoded: "raw-encoded", message_id: "echoed@x",
          subject: "Re: hi", recipient: "to@x")
      }

      it 'records nothing more' do
        described_class.new.perform(draft.id)
        msg = Message.find_by!(message_id: 'echoed@x')
        echo = <<~EML
          From: Alice <a@b>
          To: list@example.com
          Subject: Re: hi
          Message-ID: <echoed@x>
          Date: #{Time.current.rfc2822}

          hello
        EML

        expect { EmailIngestor.new.ingest_raw(echo, mailing_list: list) }.not_to change(FeedEvent, :count)
        expect(msg.reload.state).to eq(Message::STATE_SENT)
        expect(FeedEvent.where(message_id: msg.id).pluck(:event_type)).to eq(%w[message.received])
      end
    end

    it 'still sends when the recorder fails' do
      allow(FeedEvent).to receive(:insert_all).and_raise(ActiveRecord::StatementInvalid, 'boom')
      allow(Rails.logger).to receive(:warn)

      described_class.new.perform(draft.id)

      expect(Message.find_by!(message_id: '<m@x>')).to be_pending
      expect(draft.reload.status).to eq(OutgoingDraft::STATUS_SENT)
      expect(Rails.logger).to have_received(:warn).with(/message\.received/)
    end
  end
end
