class ForgottenAccessMailsJob < ApplicationJob
  def perform
    AccessMail.forgotten.find_each(&:enqueue)
  end
end
