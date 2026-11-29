require "rails_helper"

RSpec.describe Lineage::HelperDiffs do
  def patch(path, *lines, heading: "")
    old = lines.count { |l| !l.start_with?("+") }
    new = lines.count { |l| !l.start_with?("-") }
    "diff --git a/#{path} b/#{path}\n--- a/#{path}\n+++ b/#{path}\n@@ -1,#{old} +1,#{new} @@#{heading}\n#{lines.join("\n")}\n"
  end

  def parsed(*patches) = Lineage::DiffParser.parse(patches.join)

  def related(changed = 0.5) = { "file_jaccard" => 1.0, "changed_jaccard" => changed }

  let(:patchsets) do
    [ 2, 5, 9 ].map { |o| { "ordinal" => o, "message_id" => o * 10 } }
  end

  it "compares a patchset with the previous and the closest earlier one" do
    Dir.mktmpdir do |dir|
      v1 = parsed(patch("src/a.c", "+int a;", "+int b;"), patch("src/old.c", "+gone;"))
      v2 = parsed(patch("src/a.c", "+int a;", "+int c;"), patch("doc/x.sgml", "+text"))
      v3 = parsed(patch("src/a.c", "+int a;", "+int b;"))
      helper = described_class.new(dir: dir, patchsets: patchsets, parsed: { 20 => v1, 50 => v2, 90 => v3 })
      pairs = [
        { "later_message_id" => 50, "earlier_message_id" => 20, "later_ordinal" => 5, "earlier_ordinal" => 2, "metrics" => related },
        { "later_message_id" => 90, "earlier_message_id" => 20, "later_ordinal" => 9, "earlier_ordinal" => 2, "metrics" => related(1.0) },
        { "later_message_id" => 90, "earlier_message_id" => 50, "later_ordinal" => 9, "earlier_ordinal" => 5, "metrics" => related(0.3) }
      ]

      paths = helper.patchsets(pairs).transform_values { |list| list.map { |d| d["file"] } }

      expect(paths).to eq(50 => [ "diffs/005-vs-002.diff" ], 90 => [ "diffs/009-vs-005.diff", "diffs/009-vs-002.diff" ])
      summary = helper.patchsets(pairs)[50].first
      expect(summary).to include("changed_lines" => 2, "files_changed" => 1, "files_same" => 0, "files_added" => 1, "files_dropped" => 1)
      expect(summary["lines"]).to eq(File.read(File.join(dir, "diffs/005-vs-002.diff")).lines.size)
      expect(helper.patchsets(pairs)[90].last).to include("changed_lines" => 0, "files_same" => 1)
      text = File.read(File.join(dir, "diffs/005-vs-002.diff"))
      expect(text).to include("patchset 005 [msg:50] against patchset 002 [msg:20]")
      expect(text).to include("=== src/a.c\n", " +int a;\n", "-+int b;\n", "++int c;\n")
      expect(text).to include("=== only in patchset 005: doc/x.sgml (1 line)", "=== only in patchset 002: src/old.c (1 line)")
      expect(File.read(File.join(dir, "diffs/009-vs-002.diff"))).to include("=== same in both: src/a.c")
    end
  end

  it "skips unrelated and unparsed pairs" do
    Dir.mktmpdir do |dir|
      helper = described_class.new(dir: dir, patchsets: patchsets, parsed: { 20 => parsed(patch("a.c", "+x")), 50 => nil })
      pairs = [ { "later_message_id" => 50, "earlier_message_id" => 20, "later_ordinal" => 5, "earlier_ordinal" => 2,
                  "metrics" => { "unparsed" => true } },
                { "later_message_id" => 90, "earlier_message_id" => 20, "later_ordinal" => 9, "earlier_ordinal" => 2,
                  "metrics" => { "file_jaccard" => 0.0, "changed_jaccard" => 0.0 } } ]
      expect(helper.patchsets(pairs)).to eq({})
      expect(Dir.exist?(File.join(dir, "diffs"))).to be(false)
    end
  end

  it "compares a commit with its closest patchsets, ignoring whitespace" do
    Dir.mktmpdir do |dir|
      sha = "a" * 40
      helper = described_class.new(dir: dir, patchsets: patchsets,
                                   parsed: { 20 => parsed(patch("x.c", "+if (a)  b;", "+old();")),
                                             50 => parsed(patch("x.c", "+if (a) b;", heading: " void f(void)")),
                                             90 => parsed(patch("y.c", "+z")) })
      scores = [ { "message_id" => 20, "metrics" => related(0.5) }, { "message_id" => 50, "metrics" => related(0.9) },
                 { "message_id" => 90, "metrics" => { "file_jaccard" => 0.0, "changed_jaccard" => 0.0 } } ]

      paths = helper.commit(sha, parsed(patch("x.c", "+if (a) b;", heading: " void f(void)")), scores).map { |d| d["file"] }

      expect(paths).to eq([ "diffs/#{sha}-vs-005.diff", "diffs/#{sha}-vs-002.diff" ])
      expect(File.read(File.join(dir, paths.first))).to include("commit #{sha} against patchset 005 [msg:50]",
                                                                "=== same in both: x.c")
      older = File.read(File.join(dir, paths.last))
      expect(older).to include("-+old();")
      expect(older).not_to match(/^[-+]\+if/)
    end
  end

  it "cuts long comparisons" do
    Dir.mktmpdir do |dir|
      many = (1..600).map { |i| "+line #{i};" }
      helper = described_class.new(dir: dir, patchsets: patchsets, parsed: { 20 => parsed(patch("a.c", "+x")), 50 => parsed(patch("a.c", *many)) })
      summary = helper.patchsets([ { "later_message_id" => 50, "earlier_message_id" => 20, "later_ordinal" => 5, "earlier_ordinal" => 2,
                                     "metrics" => related } ])[50].first
      expect(summary).to include("cut" => true, "changed_lines" => 601)
      text = File.read(File.join(dir, "diffs/005-vs-002.diff"))
      expect(text.lines.size).to be <= described_class::MAX_LINES + 10
      expect(text).to match(/more lines cut/)
    end
  end
end
