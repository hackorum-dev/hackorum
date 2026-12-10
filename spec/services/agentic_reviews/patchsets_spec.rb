require "rails_helper"

RSpec.describe AgenticReviews::Patchsets do
  let(:topic) { create(:topic) }
  let(:other) { create(:topic) }
  let(:at) { 2.days.ago.change(usec: 0) }

  def patch(on, created_at)
    create(:message, topic: on, is_patch_submission: true, created_at: created_at)
  end

  it "numbers the patchsets of each topic by created_at, then id" do
    second = patch(topic, at)
    first = patch(topic, at - 1.hour)
    third = patch(topic, at)
    create(:message, topic: topic, is_patch_submission: false, created_at: at - 2.hours)
    only = patch(other, at)

    versions = described_class.versions([ topic.id, other.id ])

    expect(versions[topic.id].map { |p| [ p.message_id, p.version ] }).to eq([ [ first.id, 1 ], [ second.id, 2 ], [ third.id, 3 ] ])
    expect(versions[topic.id].first.created_at).to eq(first.created_at)
    expect(versions[other.id].map(&:to_h)).to eq([ { message_id: only.id, version: 1, created_at: only.created_at } ])
  end

  it "leaves out topics without patchsets" do
    create(:message, topic: topic, is_patch_submission: false)

    expect(described_class.versions([ topic.id ])).to eq({})
    expect(described_class.versions([])).to eq({})
  end
end
