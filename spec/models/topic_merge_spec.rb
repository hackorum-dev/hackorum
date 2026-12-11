require 'rails_helper'

RSpec.describe TopicMerge, type: :model do
  describe "validations" do
    let(:source_topic) { create(:topic) }
    let(:target_topic) { create(:topic) }
    let(:admin_user) { create(:user, admin: true) }

    it "requires source and target to be different" do
      topic_merge = build(:topic_merge, source_topic: source_topic, target_topic: source_topic, merged_by: admin_user)
      expect(topic_merge).not_to be_valid
      expect(topic_merge.errors[:target_topic]).to include('cannot be the same as source topic')
    end

    context "when source topic is already merged" do
      before do
        source_topic.update!(merged_into_topic: create(:topic))
      end

      it "is not valid" do
        topic_merge = build(:topic_merge, source_topic: source_topic, target_topic: target_topic, merged_by: admin_user)
        expect(topic_merge).not_to be_valid
        expect(topic_merge.errors[:source_topic]).to include('has already been merged')
      end
    end

    context "when target topic is merged" do
      before do
        target_topic.update!(merged_into_topic: create(:topic))
      end

      it "is not valid" do
        topic_merge = build(:topic_merge, source_topic: source_topic, target_topic: target_topic, merged_by: admin_user)
        expect(topic_merge).not_to be_valid
        expect(topic_merge.errors[:target_topic]).to include('has been merged into another topic')
      end
    end
  end
end
