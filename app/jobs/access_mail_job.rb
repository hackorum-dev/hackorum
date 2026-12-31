class AccessMailJob < ApplicationJob
  class NotSent < StandardError; end

  retry_on NotSent, wait: :polynomially_longer, attempts: 6 do |job, _error|
    AccessMail.where(id: job.arguments.first).delete_all
  end

  def perform(id)
    AccessMail.transaction do
      mail = AccessMail.lock("FOR UPDATE SKIP LOCKED").find_by(id: id)
      next unless mail

      deliver(mail)
      mail.delete
    end
  end

  private

  # Keeps the address out of the log: the mailer logs the mail, and the message of an error can have it.
  def deliver(mail)
    ActionMailer::Base.logger.silence { UserMailer.access_changed(mail).deliver_now }
  rescue StandardError => e
    raise NotSent.new(e.class.name), cause: nil
  end
end
