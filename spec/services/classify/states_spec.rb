require "rails_helper"

RSpec.describe Classify::States do
  let(:topic) { create(:topic) }
  let(:bot) { Classify::Setup.call! }

  def run_for(topic, **attrs)
    create(:classification_run, topic: topic, kind: "bug", not_a_bug: false, **attrs)
  end

  it "seeds from run" do
    run = run_for(topic, kind: "feature", size: "major", enhancement: true)
    state = described_class.from_run!(run)
    expect(state).to have_attributes(kind: "feature", size: "major", enhancement: true, not_a_bug: false,
                                     human: false, classification_run_id: run.id)
  end

  it "rerun follows when not human" do
    described_class.from_run!(run_for(topic))
    described_class.from_run!(run_for(topic, kind: "docs"))
    expect(ClassificationState.find_by(topic_id: topic.id).kind).to eq("docs")
    edit = WikiEdit.where(domain: "classification", kind: "llm_rerun").last
    expect(edit.diff).to include("kind" => %w[bug docs])
  end

  it "rerun keeps human values and flags llm_differs" do
    described_class.from_run!(run_for(topic))
    state = ClassificationState.find_by(topic_id: topic.id)
    state.update!(kind: "refactor", human: true)
    described_class.from_run!(run_for(topic, kind: "docs"))
    expect(state.reload).to have_attributes(kind: "refactor", llm_differs: true)
  end

  it "rerun repeating previous answer stays quiet" do
    described_class.from_run!(run_for(topic))
    ClassificationState.find_by(topic_id: topic.id).update!(kind: "refactor", human: true)
    expect { described_class.from_run!(run_for(topic)) }.not_to change(WikiEdit, :count)
    expect(ClassificationState.find_by(topic_id: topic.id).llm_differs).to be(false)
  end

  describe ".backfill!" do
    before { bot }

    def bot_note(topic, tags)
      note = create(:note, topic: topic, author: bot, global: true, body: "@global " + tags.map { |t| "##{t}" }.join(" "))
      note
    end

    it "turns an edited bot note into a human state with its tags" do
      run_for(topic, kind: "bug")
      note = bot_note(topic, %w[bug])
      editor = create(:user)
      note.update_columns(last_editor_id: editor.id)
      note.note_tags.destroy_all
      %w[feature minor enhancement].each { |t| note.note_tags.create!(tag: t) }
      expect(described_class.backfill!).to eq(1)
      expect(ClassificationState.find_by(topic_id: topic.id)).to have_attributes(
        human: true, kind: "feature", size: "minor", enhancement: true)
    end

    def edit_note(note, tags)
      note.update_columns(last_editor_id: create(:user).id)
      note.note_tags.destroy_all
      tags.each { |t| note.note_tags.create!(tag: t) }
    end

    it "falls back to the run when an edited note has no kind tag" do
      run_for(topic, kind: "docs")
      edit_note(bot_note(topic, %w[docs]), %w[major])
      expect(described_class.backfill!).to eq(1)
      expect(ClassificationState.find_by(topic_id: topic.id)).to have_attributes(human: true, kind: "docs", size: nil)
    end

    it "fills a missing size from the run or a default" do
      run_for(topic, kind: "feature", size: "major", enhancement: false)
      edit_note(bot_note(topic, %w[feature major]), %w[feature])
      other = create(:topic)
      run_for(other, kind: "docs")
      edit_note(bot_note(other, %w[docs]), %w[performance enhancement])
      expect(described_class.backfill!).to eq(2)
      expect(ClassificationState.find_by(topic_id: topic.id)).to have_attributes(human: true, size: "major", enhancement: false)
      expect(ClassificationState.find_by(topic_id: other.id)).to have_attributes(human: true, kind: "performance", size: "minor", enhancement: true)
    end

    it "keeps run values for a deleted bot note but marks human" do
      run_for(topic, kind: "docs")
      bot_note(topic, %w[docs]).update_columns(deleted_at: Time.current)
      described_class.backfill!
      expect(ClassificationState.find_by(topic_id: topic.id)).to have_attributes(human: true, kind: "docs")
    end

    it "skips runs that cannot validate and reports them" do
      run_for(topic, kind: "docs")
      bad_topic = create(:topic)
      bad = run_for(bad_topic, kind: "feature", size: "minor", enhancement: false)
      bad.update_columns(size: nil)
      skipped = []
      expect(described_class.backfill!(skipped: skipped)).to eq(1)
      expect(ClassificationState.find_by(topic_id: topic.id)).to be_present
      expect(ClassificationState.find_by(topic_id: bad_topic.id)).to be_nil
      expect(skipped).to match([ a_hash_including(topic_id: bad_topic.id, run_id: bad.id, error: a_string_matching(/Size/)) ])
    end

    it "leaves untouched bot notes as llm state" do
      run_for(topic, kind: "docs")
      bot_note(topic, %w[docs])
      described_class.backfill!
      expect(ClassificationState.find_by(topic_id: topic.id).human).to be(false)
    end
  end
end
