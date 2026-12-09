class BugThreadFactsJob < ApplicationJob
  queue_as :default

  def perform
    Bugs::ThreadFacts.rebuild!
  end
end
