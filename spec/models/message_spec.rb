require 'rails_helper'

RSpec.describe Message, type: :model do
  describe 'is_patch_submission' do
    let(:message) { create(:message) }

    it 'recognizes .patch.gz as a patch submission' do
      create(:attachment, message: message, file_name: "0001-feature.patch.gz", content_type: "application/gzip")
      expect(message.reload.is_patch_submission).to eq(true)
    end

    it 'ignores attachments with nocfbot in the name' do
      create(:attachment, message: message, file_name: "0001-nocfbot.patch")
      expect(message.reload.is_patch_submission).to eq(false)
    end

    it 'is true if at least one attachment qualifies even when others are excluded' do
      create(:attachment, message: message, file_name: "0001-nocfbot.patch")
      create(:attachment, message: message, file_name: "0002-real.patch")
      expect(message.reload.is_patch_submission).to eq(true)
    end

    it 'flips back to false when the last patch is destroyed' do
      attachment = create(:attachment, :patch_file, message: message, file_name: "0001-feature.patch")
      expect(message.reload.is_patch_submission).to eq(true)
      attachment.destroy!
      expect(message.reload.is_patch_submission).to eq(false)
    end

    it 'recognizes bare "diff" basename with path prefix' do
      create(:attachment, message: message, file_name: "/bjm/diff", content_type: "text/plain")
      expect(message.reload.is_patch_submission).to eq(true)
    end

    it 'does not flag arbitrary filenames ending in "patch" without a separator' do
      create(:attachment, message: message, file_name: "mypatch", content_type: "text/plain")
      expect(message.reload.is_patch_submission).to eq(false)
    end
  end
  describe "patchset feed event" do
    let(:message) { create(:message) }

    def posted
      FeedEvent.where(event_type: "patchset.posted", message_id: message.id)
    end

    it "is recorded when the first patch attachment arrives, once" do
      create(:attachment, message: message, file_name: "notes.txt", content_type: "text/plain")
      expect(posted.count).to eq(0)

      create(:attachment, message: message, file_name: "0001-x.patch")
      create(:attachment, message: message, file_name: "0002-y.patch")

      expect(posted.count).to eq(1)
      expect(posted.sole.occurred_at).to eq(message.reload.created_at)
    end

    it "is not repeated when the flag goes away and comes back" do
      attachment = create(:attachment, message: message, file_name: "0001-x.patch")
      first_id = posted.sole.id
      attachment.destroy!
      expect(message.reload.is_patch_submission).to be(false)

      create(:attachment, message: message, file_name: "0001-x.patch")

      expect(message.reload.is_patch_submission).to be(true)
      expect(posted.pluck(:id)).to eq([ first_id ])
    end

    it "does not stop the attachment from saving when the recorder fails" do
      allow(FeedEvent).to receive(:insert_all).and_raise(ActiveRecord::StatementInvalid, "boom")
      allow(Rails.logger).to receive(:warn)

      create(:attachment, message: message, file_name: "0001-x.patch")

      expect(message.reload.is_patch_submission).to be(true)
      expect(Rails.logger).to have_received(:warn).with(/patchset\.posted/)
    end
  end
end
