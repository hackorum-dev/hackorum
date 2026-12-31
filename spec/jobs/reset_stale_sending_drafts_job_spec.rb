require 'rails_helper'

RSpec.describe ResetStaleSendingDraftsJob do
  it 'rechecks the row at the write even after the advisory lock was taken' do
    first, second = create_list(:outgoing_draft, 2, status: 'sending', sending_started_at: 1.hour.ago)
    allow(SendOutgoingMessageJob).to receive(:reopen).and_wrap_original do |original, row, message|
      if row.id == first.id
        first.update!(status: 'sent', sending_started_at: nil)
        create(:outgoing_draft, user: first.user, reply_to_message: first.reply_to_message)
      end
      original.call(row, message)
    end
    described_class.perform_now
    expect(first.reload).to be_sent
    expect(second.reload).to be_idle
  end

  it 'resets drafts stuck in sending older than 20 minutes' do
    fresh = create(:outgoing_draft, status: 'sending', sending_started_at: 1.minute.ago)
    stale = create(:outgoing_draft, status: 'sending', sending_started_at: 1.hour.ago)
    described_class.new.perform
    expect(fresh.reload).to be_sending
    expect(stale.reload).to be_idle
    expect(stale.last_send_error).to include('stuck')
    expect(stale.last_send_error).to end_with(SendOutgoingMessageJob::NOT_SENT)
    expect(stale.sending_started_at).to be_nil
  end

  it 'keeps the id and warns about possible delivery after handover' do
    draft = create(:outgoing_draft, status: 'sending', sending_started_at: 1.hour.ago, rfc_message_id: '<a@b>')
    described_class.perform_now
    expect(draft.reload).to have_attributes(status: 'idle', sending_started_at: nil, rfc_message_id: '<a@b>')
    expect(draft.last_send_error).to end_with(SendOutgoingMessageJob::IN_DOUBT)
    expect(draft.last_send_error).not_to include('try again')
  end

  it 'rechecks completed and restarted sends after the scan' do
    completed, restarted = create_list(:outgoing_draft, 2, status: 'sending', sending_started_at: 1.hour.ago)
    scan = OutgoingDraft.stale_sending
    allow(OutgoingDraft).to receive(:stale_sending).and_return(scan)
    allow(scan).to receive(:select).and_return(scan)
    allow(scan).to receive(:find_each).and_yield(completed).and_yield(restarted)
    OutgoingDraft.find(completed.id).update!(status: 'sent', sending_started_at: nil)
    OutgoingDraft.find(restarted.id).update!(sending_started_at: Time.current)

    described_class.perform_now
    expect(completed.reload).to have_attributes(status: 'sent', last_send_error: nil)
    expect(restarted.reload).to have_attributes(status: 'sending', last_send_error: nil)
  end

  it 'skips a slow sender without delaying other resets' do
    slow, abandoned = create_list(:outgoing_draft, 2, status: 'sending', sending_started_at: 1.hour.ago)
    other = PG.connect(ActiveRecord::Base.lease_connection.raw_connection.conninfo_hash.compact)
    begin
      a, b = AdvisoryLock.send(:hash_to_two_ints, "outgoing_draft:#{slow.id}")
      other.exec_params('SELECT pg_advisory_lock($1, $2)', [ a, b ])
      described_class.perform_now
      expect(slow.reload).to be_sending
      expect(abandoned.reload).to be_idle
    ensure
      other.close
    end
    described_class.perform_now
    expect(slow.reload).to be_idle
  end

  it 'leaves idle drafts alone' do
    idle = create(:outgoing_draft, status: 'idle')
    described_class.new.perform
    expect(idle.reload).to be_idle
    expect(idle.last_send_error).to be_nil
  end

  it 'uses strict-less-than at the boundary' do
    travel_to(Time.current) do
      at_threshold = create(:outgoing_draft, status: 'sending',
                            sending_started_at: 20.minutes.ago)
      one_second_past = create(:outgoing_draft, status: 'sending',
                               sending_started_at: 20.minutes.ago - 1.second)
      described_class.new.perform
      expect(at_threshold.reload).to be_sending,
        'a row with sending_started_at == threshold is NOT stale (strict <)'
      expect(one_second_past.reload).to be_idle
    end
  end
end
