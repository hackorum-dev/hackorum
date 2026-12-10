require "rails_helper"

RSpec.describe Triage::BotNote do
  before { Triage::Setup.call! }

  let(:topic) { create(:topic) }

  it "writes tags in order and the text below" do
    expect(described_class.new(topic).write!(tags: %w[has-test confirmed-bug reproduced impact-high], text: "Fails on 16+.")).to eq(:created)
    note = described_class.new(topic).note
    expect(note.body).to eq("@global #reproduced #confirmed-bug #impact-high #has-test\nFails on 16+.")
    expect(note).to have_attributes(global: true, author_id: Triage.bot_user.id)
    expect(note.note_tags.pluck(:tag)).to match_array(%w[reproduced confirmed-bug impact-high has-test])
  end

  it "neutralizes tag and mention look-alikes in the text" do
    text = "BUG #19843, see @tom and #regression; mail user@example.com"
    described_class.new(topic).write!(tags: %w[needs-info], text:)
    note = described_class.new(topic).note
    expect(note.body.lines.last).to eq("BUG 19843, see tom and regression; mail user@example.com")
    expect(note.note_tags.pluck(:tag)).to eq(%w[needs-info])
    expect(note.note_mentions).to be_empty
  end

  it "updates and reports unchanged" do
    bn = described_class.new(topic)
    bn.write!(tags: %w[needs-info], text: "a")
    expect(bn.write!(tags: %w[needs-info], text: "a")).to eq(:unchanged)
    expect(bn.write!(tags: %w[likely-not-a-bug], text: "b")).to eq(:updated)
    expect(bn.note.note_tags.pluck(:tag)).to eq(%w[likely-not-a-bug])
  end

  it "does not see the classify bot's note as its own" do
    Classify::Setup.call!
    Classify::BotNote.new(topic).write!(%w[bug])
    expect(described_class.new(topic).note).to be_nil
  end

  it "cuts long text and never writes a blank one" do
    expect(described_class.plain("x\n" * 2000).size).to be <= 1500
    expect(described_class.plain("  ")).to eq("No summary.")
  end

  it "sorts tags whatever order they are given" do
    bn = described_class.new(topic)
    bn.write!(tags: %w[has-test needs-info], text: "t")
    expect(bn.tags).to eq(%w[needs-info has-test])
  end

  it "rejects unknown and empty tags before writing" do
    bn = described_class.new(topic)
    expect { bn.write!(tags: %w[bug], text: "t") }.to raise_error(ArgumentError)
    expect { bn.write!(tags: [], text: "t") }.to raise_error(ArgumentError)
    expect(Note.where(topic:)).to be_empty
  end

  it "writes a fresh note after the old one was deleted" do
    bn = described_class.new(topic)
    bn.write!(tags: %w[needs-info], text: "t")
    bn.note.update!(deleted_at: Time.current)
    expect(described_class.new(topic).write!(tags: %w[needs-info], text: "t")).to eq(:created)
    expect(Note.where(topic:).count).to eq(2)
  end

  it "can not write classify tags" do
    Classify::Setup.call!
    body = "@global #bug\nx"
    expect { NoteBuilder.new(author: Triage.bot_user).create!(topic:, body:) }
      .to raise_error(NoteBuilder::Error, "#bug is set by the classify workflow, use its dialog to change it")
  end

  it "has no tags without a note" do
    expect(described_class.new(topic).tags).to eq([])
  end

  it "maps topics to the triage bot's tags only" do
    described_class.new(topic).write!(tags: %w[reproduced has-test], text: "t")
    expect(described_class.tags_by_topic([ topic.id ])).to eq(topic.id => %w[reproduced has-test])
  end

  describe ".plain" do
    {
      "##tag" => "##tag",
      "@@name" => "@@name",
      "a #b#c" => "a b#c",
      "(#x)" => "(x)",
      "x\n#y" => "x\ny",
      "#1 @x" => "1 x",
      '#@a' => "a",
      'x #@a' => "x a",
      ' #@a #@b' => "a b",
      '@#a' => "a",
      "#1" => "1",
      "a\n\n\n\n b  \n" => "a\n\n b",
      "" => "No summary."
    }.each do |input, output|
      it "maps #{input.inspect}" do
        expect(described_class.plain(input)).to eq(output)
      end
    end

    it "leaves no tag or mention in any result" do
      out = described_class.plain("#1 @x\n#y (#z) a #b#c ##q @@n " * 5)
      expect(out.scan(Note::TAG_PATTERN) + out.scan(Note::MENTION_PATTERN)).to be_empty
    end

    it "leaves no tag or mention in nasty strings" do
      nasty = [ '#@#@a', '@#@#a', '#a@b#c', '(#@x)', '#-@a', '#.@a', '#@@a', '@#a', '#@a #@b', "x\n#@y",
                '#_@1.', '@@##a', '##@@a b', '-#@a-', 'a#@b@#c', '#@ #@a', "\n#@\n@#a", '.#@a.', '#@a-@#b_', '!#@a!' ]
      nasty.each do |s|
        out = described_class.plain(s)
        expect(out).not_to match(Note::TAG_PATTERN), s.inspect
        expect(out).not_to match(Note::MENTION_PATTERN), s.inspect
      end
    end

    it "writes a #@name text with exactly the given tags" do
      described_class.new(topic).write!(tags: %w[needs-info], text: 'see #@bogus and #@needs-info')
      note = described_class.new(topic).note
      expect(note.note_tags.pluck(:tag)).to eq(%w[needs-info])
      expect(note.note_mentions).to be_empty
    end

    it "cuts at a line end, or hard on a long first line" do
      text = (%w[word] * 400).join("\n")
      cut = described_class.plain(text)
      expect(cut.size).to be <= 1500
      expect(cut).to end_with("word")
      expect(described_class.plain("y" * 5000).size).to eq(1500)
    end

    it "writes a note made only of look-alikes" do
      described_class.new(topic).write!(tags: %w[needs-info], text: "#1 @x")
      expect(described_class.new(topic).note.body).to eq("@global #needs-info\n1 x")
    end

    it "writes a look-alike at the start of the text" do
      expect(described_class.new(topic).write!(tags: %w[needs-info], text: "#1 first\n@x second")).to eq(:created)
    end
  end
end
