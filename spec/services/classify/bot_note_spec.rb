require "rails_helper"

RSpec.describe Classify::BotNote do
  before { Classify::Setup.call! }

  let(:topic) { create(:topic) }
  let(:bot_note) { described_class.new(topic) }

  it "creates and updates one tag-only global note" do
    expect(bot_note.write!(%w[feature moderate])).to eq(:created)
    expect(bot_note.write!(%w[feature moderate])).to eq(:unchanged)
    expect(bot_note.write!(%w[feature major])).to eq(:updated)
    note = Note.where(topic:).sole
    expect(note).to have_attributes(global: true, author: Classify.bot_user, body: "@global #feature #major")
    expect(note.tag_only?).to be(true)
  end

  it "writes the tags of a state" do
    state = create(:classification_state, topic:, kind: "feature", size: "major", enhancement: true)
    expect(bot_note.write_state!(state)).to eq(:created)
    expect(bot_note.write_state!(state)).to eq(:unchanged)
    expect(bot_note.tags).to eq(%w[feature major enhancement])
  end

  it "overwrites an edited note and recreates a deleted one" do
    bot_note.write!(%w[feature minor])
    bot_note.note.update_columns(body: "@global #feature #moderate", last_editor_id: create(:user).id)
    bot_note.note.note_tags.destroy_all
    expect(bot_note.write!(%w[feature minor])).to eq(:updated)
    bot_note.note.update!(deleted_at: Time.current)
    expect(bot_note.write!(%w[bug])).to eq(:created)
    expect(bot_note.tags).to eq(%w[bug])
  end

  describe ".sync_all!" do
    it "writes notes for states only, idempotently" do
      create(:classification_state, topic:, kind: "bug")
      stateless = create(:topic)
      expect(described_class.sync_all!).to eq(created: 1)
      expect(described_class.sync_all!).to eq(unchanged: 1)
      expect(described_class.new(stateless).note).to be_nil
    end
  end

  it "sync_all skips states of merged-away topics" do
    merged = create(:topic, merged_into_topic: create(:topic))
    create(:classification_state, topic: merged, kind: "bug")
    expect(described_class.sync_all!).to eq({})
  end

  it "ignores other users' global tags" do
    other = Note.create!(topic:, author: create(:user), body: "@global #major", global: true)
    other.note_tags.create!(tag: "major")
    bot_note.write!(%w[feature minor])
    expect(described_class.tags_by_topic([ topic.id ])).to eq(topic.id => %w[feature minor])
  end
end

RSpec.describe Classify::BotNote, ".tags_by_topic without bot" do
  it "returns no tags when the bot user does not exist" do
    expect(described_class.tags_by_topic([ create(:topic).id ])).to eq({})
  end
end

RSpec.describe Classify::BotNote, "without the bot user" do
  it "fails clearly" do
    topic = create(:topic)
    create(:classification_state, topic:, kind: "bug")
    expect { described_class.sync_all! }.to raise_error(ActiveRecord::RecordNotFound)
  end
end
