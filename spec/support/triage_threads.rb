module TriageThreads
  def classify_topic(topic, tags)
    size = Classify.size(tags)
    state = ClassificationState.find_or_initialize_by(topic_id: topic.id)
    state.update!(kind: Classify.kind(tags), size:, enhancement: size ? Classify.enhancement?(tags) : nil,
                  not_a_bug: tags.include?("not-a-bug"))
    Classify::BotNote.new(topic).write_state!(state)
  end

  def bug_thread(tags: %w[bug], last_at: 1.day.ago, messages: 2)
    topic = create(:topic)
    (messages - 1).times { |i| create(:message, topic:, created_at: last_at - (messages - i).hours) }
    create(:message, topic:, created_at: last_at)
    topic.reload.update_columns(last_message_at: last_at)
    Classify::Setup.call!
    classify_topic(topic, tags)
    run = create(:classification_run, topic:, kind: Classify.kind(tags), not_a_bug: tags.include?("not-a-bug"))
    ClassificationState.where(topic_id: topic.id).update_all(classification_run_id: run.id)
    topic.reload
  end
end

RSpec.configure do |config|
  config.include TriageThreads
end
