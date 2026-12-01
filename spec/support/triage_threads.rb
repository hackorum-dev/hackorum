module TriageThreads
  def bug_thread(tags: %w[bug], last_at: 1.day.ago, messages: 2)
    topic = create(:topic)
    (messages - 1).times { |i| create(:message, topic:, created_at: last_at - (messages - i).hours) }
    create(:message, topic:, created_at: last_at)
    topic.reload.update_columns(last_message_at: last_at)
    Classify::Setup.call!
    Classify::BotNote.new(topic).write!(tags)
    topic.reload
  end
end

RSpec.configure do |config|
  config.include TriageThreads
end
