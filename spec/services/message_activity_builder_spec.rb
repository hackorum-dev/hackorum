# frozen_string_literal: true

require 'rails_helper'

RSpec.describe MessageActivityBuilder do
  let(:topic) { create(:topic) }
  let(:sender_user) { create(:user) }
  let(:sender_alias) { create(:alias, user: sender_user) }
  let(:message) { create(:message, topic: topic, sender: sender_alias) }
  let(:builder) { described_class.new(message) }

  describe "#process!" do
    context "auto-starring" do
      it "stars topic for registered user sender" do
        expect {
          builder.process!
        }.to change { TopicStar.count }.by(1)

        star = TopicStar.last
        expect(star.user).to eq(sender_user)
        expect(star.topic).to eq(topic)
      end

      it "does not star for guest sender (no user_id)" do
        guest_alias = create(:alias, user: nil)
        guest_message = create(:message, topic: topic, sender: guest_alias)
        guest_builder = described_class.new(guest_message)

        expect {
          guest_builder.process!
        }.not_to change { TopicStar.count }
      end

      it "is idempotent - handles existing stars gracefully" do
        # Create initial star
        TopicStar.create!(user: sender_user, topic: topic)

        # Should not raise error or create duplicate
        expect {
          builder.process!
        }.not_to change { TopicStar.count }

        # Should still have exactly one star
        expect(TopicStar.where(user: sender_user, topic: topic).count).to eq(1)
      end

      it "handles race conditions with RecordNotUnique" do
        # Simulate race condition by stubbing to raise then succeed
        allow(TopicStar).to receive(:find_or_create_by).and_raise(ActiveRecord::RecordNotUnique)

        # Should not raise error
        expect {
          builder.process!
        }.not_to raise_error
      end
    end

    context "marking message as read for sender" do
      it "marks the message read and the thread aware for a registered sender" do
        builder.process!

        expect(MessageReadRange.covering?(user: sender_user, topic: topic, message_id: message.id)).to be true
        expect(ThreadAwareness.covering?(user: sender_user, topic: topic, message_id: message.id)).to be true
      end

      it "marks nothing for a guest sender" do
        guest_alias = create(:alias, user: nil)
        guest_message = create(:message, topic: topic, sender: guest_alias)
        guest_builder = described_class.new(guest_message)

        expect {
          guest_builder.process!
        }.not_to change { [ MessageReadRange.count, ThreadAwareness.count ] }
      end
    end

    context "activity creation" do
      let(:starring_user1) { create(:user) }
      let(:starring_user2) { create(:user) }

      before do
        create(:topic_star, user: starring_user1, topic: topic)
        create(:topic_star, user: starring_user2, topic: topic)
      end

      it "creates activities for all users who starred the topic except the sender" do
        expect {
          builder.process!
        }.to change { Activity.count }.by(2) # 2 starring users, sender is excluded

        activities = Activity.where(activity_type: "topic_message_received")
        expect(activities.pluck(:user_id)).to match_array([ starring_user1.id, starring_user2.id ])
        expect(activities.first.payload).to eq("topic_id" => topic.id, "message_id" => message.id)
      end

      it "does not create an activity for the sender even if they starred the topic" do
        # Sender also has the topic starred
        create(:topic_star, user: sender_user, topic: topic)

        builder.process!

        sender_activity = Activity.find_by(user: sender_user, subject: message)
        expect(sender_activity).to be_nil
      end
    end

    it "gives the account of an untrusted author no star or read state, but a notification like the others" do
      create(:topic_star, user: sender_user, topic: topic)
      other = create(:topic_star, topic: topic).user
      described_class.new(message, trusted_author: false).process!

      expect(Activity.pluck(:user_id)).to contain_exactly(sender_user.id, other.id)
      expect([ MessageReadRange.count, ThreadAwareness.count ]).to eq([ 0, 0 ])

      TopicStar.delete_all
      expect { described_class.new(message, trusted_author: false).process! }.not_to change(TopicStar, :count)
    end

    context "edge cases" do
      it "handles sender who is not a registered user" do
        guest_alias = create(:alias, user: nil)
        guest_message = create(:message, topic: topic, sender: guest_alias)
        guest_builder = described_class.new(guest_message)

        starring_user = create(:user)
        create(:topic_star, user: starring_user, topic: topic)

        expect {
          guest_builder.process!
        }.to change { Activity.count }.by(1)

        activity = Activity.find_by(user: starring_user)
        expect(activity).to be_present
        expect(activity.read_at).to be_nil

        expect(TopicStar.where(topic: topic).pluck(:user_id)).to eq([ starring_user.id ])
      end

      it "wraps operations in transaction" do
        allow_any_instance_of(described_class).to receive(:fan_out_to_starring_users)
          .and_raise(StandardError, "Simulated error")

        expect {
          expect { builder.process! }.to raise_error(StandardError, "Simulated error")
        }.not_to change { TopicStar.count }
      end
    end
  end
end
