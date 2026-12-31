# frozen_string_literal: true

# A mail that waits until AccessMailJob has sent it. Saved together with the change that it is about.
class AccessMail < ApplicationRecord
  after_create_commit :enqueue

  # longer than all attempts of the job
  scope :forgotten, -> { where(created_at: ...1.hour.ago) }

  def enqueue
    AccessMailJob.perform_later(id)
  rescue StandardError => e
    # the change is saved already, ForgottenAccessMailsJob tries it again
    Rails.logger.error("Access mail #{id} not enqueued: #{e.class}")
  end
end
