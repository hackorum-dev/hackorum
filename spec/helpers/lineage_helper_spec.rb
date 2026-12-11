require "rails_helper"

RSpec.describe LineageHelper, type: :helper do
  let(:ordinals) { { 42 => 7 } }
  let(:sha) { "a" * 40 }

  describe "#lineage_text" do
    it "escapes html" do
      expect(helper.lineage_text("a <b> c", ordinals)).to eq("a &lt;b&gt; c")
    end

    it "links message tokens by ordinal" do
      expect(helper.lineage_text("see [msg:42]", ordinals)).to eq('see <a href="#message-42">#7</a>')
    end

    it "falls back to the id for unknown messages" do
      expect(helper.lineage_text("see [msg:99]", ordinals)).to eq('see <a href="#message-99">#99</a>')
    end

    it "links commit tokens" do
      html = helper.lineage_text("in [commit:#{sha}]", ordinals)
      expect(html).to include(%(href="https://github.com/postgres/postgres/commit/#{sha}"))
      expect(html).to include('target="_blank"')
      expect(html).to include('rel="noopener"')
      expect(html).to include(">aaaaaaaaaa</a>")
    end
  end

  describe "topic tokens" do
    it "links topic tokens" do
      html = helper.lineage_text("came from [topic:5]", {})
      expect(html).to include(%(href="#{topic_path(5)}"))
      expect(html).to include("thread #5")
      expect(helper.lineage_plain("came from [topic:5]", {})).to eq("came from thread #5")
    end
  end

  describe "#lineage_plain" do
    it "replaces tokens with plain text" do
      expect(helper.lineage_plain("[msg:42] [msg:99] [commit:#{sha}] <x>", ordinals)).to eq("#7 #99 aaaaaaaaaa <x>")
    end
  end

  describe "#story_chapters" do
    let(:chapters) { double(index_of: nil).tap { |c| allow(c).to receive(:index_of) { |id| { 1 => 0, 2 => 1, 3 => 1, 4 => 2 }[id] } } }

    it "groups by first message ref and inherits for lines without one" do
      lines = [ "intro", "a [msg:1]", "b [msg:2]", "no ref", "c [msg:3]", "d [msg:4] [msg:1]" ]
      expect(helper.story_chapters(lines, chapters)).to eq(
        [ [ 0, [ "intro", "a [msg:1]" ] ], [ 1, [ "b [msg:2]", "no ref", "c [msg:3]" ] ], [ 2, [ "d [msg:4] [msg:1]" ] ] ]
      )
    end

    it "merges lines of a chapter that come back later, in chapter order" do
      lines = [ "b [msg:2]", "a [msg:1]", "c [msg:3]" ]
      expect(helper.story_chapters(lines, chapters)).to eq([ [ 0, [ "a [msg:1]" ] ], [ 1, [ "b [msg:2]", "c [msg:3]" ] ] ])
    end

    it "keeps unknown message refs in the current chapter" do
      expect(helper.story_chapters([ "a [msg:2]", "b [msg:99]" ], chapters)).to eq([ [ 1, [ "a [msg:2]", "b [msg:99]" ] ] ])
    end
  end

  describe "#story_dot_class" do
    it "classifies by commit ref" do
      revert = "b" * 40
      expect(helper.story_dot_class("x [commit:#{sha}]", Set[revert])).to eq("is-commit")
      expect(helper.story_dot_class("x [commit:#{revert}]", Set[revert])).to eq("is-revert")
      expect(helper.story_dot_class("x", Set.new)).to eq("is-talk")
    end
  end

  describe "#lineage_step_words" do
    it "falls back to the raw kind and drops a missing parent" do
      expect(helper.lineage_step_words("odd_one", 2)).to eq([ "odd one", 2, nil ])
      expect(helper.lineage_step_words("rebase", nil)).to eq([ "rebase", nil, nil ])
    end
  end
end
