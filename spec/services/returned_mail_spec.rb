require "rails_helper"

RSpec.describe "Returned mail" do
  let(:sender) { create(:alias) }
  let(:topic) { create(:topic, creator: sender, created_at: old) }
  let(:old) { Time.utc(2026, 12, 31, 23, 55) }
  let(:date) { old + 15.minutes }

  def post_at(time)
    create(:message, topic: topic, sender: sender, sender_person: sender.person, created_at: time)
  end

  def merge(source, target)
    expect(TopicMergeService.new(source_topic: source, target_topic: target, merged_by: nil, automatic: true).call).to be_success
  end

  it "uses the higher id on ties and records the earliest participation" do
    post_at(old)
    last = post_at(old)
    post_at(old - 1.hour)
    expect(topic.reload.last_message_id).to eq(last.id)
    expect(topic.topic_participants.sole.first_message_at).to eq(old - 1.hour)
  end

  it "uses the current date even when feed recording starts from a stale object" do
    message = post_at(old)
    Message.where(id: message.id).update_all(created_at: date)
    FeedEvents::Recorder.message_received(message)
    FeedEvents::Recorder.patchset_posted(message)
    expect(FeedEvent.where(message_id: message.id).pluck(:occurred_at)).to eq([ date, date ])
  end

  it "corrects a copied start through two merges and clears stale summaries without moving the target start" do
    message = post_at(old)
    mid = create(:topic, creator: sender, created_at: old)
    target = create(:topic, creator: sender, created_at: old)
    merge(topic, mid)
    merge(mid, target)
    [ topic, mid ].each do |source|
      source.update_columns(message_count: 1, last_message_at: old, last_message_id: message.id,
                            last_sender_person_id: sender.person_id, participant_count: 1,
                            contributor_participant_count: 1, highest_contributor_type: "committer")
      TopicParticipant.create!(topic: source, person: sender.person, message_count: 1, first_message_at: old, last_message_at: old)
    end
    message.reload.update_columns(created_at: date)
    Outgoing::Correction.refresh!(message, old)
    expect(topic.reload.created_at).to eq(date)
    expect(mid.reload.created_at).to eq(old)
    expect(target.reload.created_at).to eq(old)
    expect(target.last_message_at).to eq(date)
    expect(target.topic_participants.sole.first_message_at).to eq(date)
    [ topic, mid ].each do |source|
      expect(source.topic_participants.reload).to be_empty
      expect(source).to have_attributes(message_count: 0, last_message_at: nil, last_message_id: nil,
        last_sender_person_id: nil, participant_count: 0, contributor_participant_count: 0, highest_contributor_type: nil)
    end
  end

  it "keeps recorded time and feed id, updates occurrence and preserves independent starts" do
    message = post_at(old)
    topic.update_columns(created_at: old - 1.hour)
    FeedEvents::Recorder.message_received(message)
    event = FeedEvent.where(message_id: message.id).sole
    recorded = event.created_at
    message.update_columns(created_at: date)
    Outgoing::Correction.refresh!(message, old)
    expect(topic.reload.created_at).to eq(old - 1.hour)
    expect(event.reload).to have_attributes(created_at: recorded, occurred_at: date)
  end
end
