class ResetStaleSendingDraftsJob < ApplicationJob
  queue_as :default

  def perform
    OutgoingAttempt.clear_old_evidence!
    OutgoingDraft.stale_sending.select(:id, :send_generation, :sending_started_at).find_each do |stale|
      OutgoingDraft.with_send_lock(stale.id, stale.send_generation, wait: false) do |draft|
        next unless draft.sending_started_at == stale.sending_started_at

        SendOutgoingMessageJob.reopen(draft, "Send was stuck.")
      end
    end
  end
end
