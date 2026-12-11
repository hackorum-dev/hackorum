require "rails_helper"

RSpec.describe MessageMailingList, type: :model do
  describe "after_create callback" do
    let(:mailing_list) { create(:mailing_list) }
    let(:topic) { create(:topic) }
    let(:message) { create(:message, topic: topic) }

    it "creates a TopicMailingList for the message's topic" do
      expect {
        MessageMailingList.create!(message: message, mailing_list: mailing_list)
      }.to change { TopicMailingList.count }.by(1)

      tml = TopicMailingList.last
      expect(tml.topic).to eq(topic)
      expect(tml.mailing_list).to eq(mailing_list)
    end
  end
end
