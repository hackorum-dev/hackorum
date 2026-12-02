require "rails_helper"

RSpec.describe Lineage::JobBundle do
  it "writes the job directory" do
    topic = create(:topic, title: "Row pattern recognition")
    m0 = create(:message, topic: topic, created_at: 3.days.ago, body: "Hi all,\n\nfirst idea.\n")
    m1 = create(:message, topic: topic, created_at: 2.days.ago, is_patch_submission: true,
                body: "On Mon, X wrote:\n> first idea.\nHere is v1.\n")
    commit = create(:commit, sha: "a" * 40)
    backport = create(:commit, sha: "b" * 40, cherry_picked_from_sha: "a" * 40, branches: [ "REL_17_STABLE" ])
    run = create(:patchset_run, topic: topic, status: "running")

    Dir.mktmpdir do |dir|
      sets_dir = File.join(dir, "patchsets")
      FileUtils.mkdir_p(File.join(sets_dir, "002"))
      patchset = Lineage::PatchsetEnumerator::Patchset.new(
        message: m1, ordinal: 2, dir: File.join(sets_dir, "002"), files: [ "0001-x.patch" ],
        parsed: Lineage::DiffParser::Result.new(files: [], subjects: [ "x" ]), parse_error: nil, nocfbot: false)
      described_class.new(run: run, topic: topic, patchsets: [ patchset ],
                          candidates: [ { commit: commit, origin: "trailer", overlap: nil,
                                          backports: [ backport ], reviewers: [ "Some Reviewer" ] } ],
                          pairs: [], branches: { m1.id => { status: "applied" } },
                          previous: nil, mode: "trailer").write(dir)

      index = JSON.parse(File.read(File.join(dir, "index.json")))
      expect(index["topic"]["id"]).to eq(topic.id)
      expect(index["patchsets"].first).to include("message_id" => m1.id, "ordinal" => 2, "dir" => "patchsets/002")
      expect(index["patchsets"].first["branch"]).to eq({ "status" => "applied" })
      expect(index["patchsets"].first).to include("changed_files" => 0)
      expect(index["patchsets"].first).not_to have_key("changed_paths")
      expect(index["candidates"].first).to include("sha" => "a" * 40, "origin" => "trailer",
                                                   "backports" => [ "b" * 40 ], "reviewers" => [ "Some Reviewer" ])
      expect(index["mode"]).to eq("trailer")
      expect(index["through_message_id"]).to eq(m1.id)
      expect(index).not_to have_key("repo_path")

      msg2 = File.read(File.join(dir, "messages", "002.txt"))
      expect(msg2).to include("Patchset: patchsets/002")
      expect(msg2).to include("Here is v1.")
      expect(msg2).not_to include("> first idea")
      expect(msg2).not_to include("wrote:")
      expect(JSON.parse(File.read(File.join(dir, "pairs.json")))).to eq([])
      expect(index).not_to include("pairs", "commit_scores")
      readme = File.read(File.join(dir, "README.md"))
      expect(readme).to include("Row pattern recognition")
      expect(readme).to include("{{repo_path}}")
      expect(JSON.parse(File.read(File.join(dir, "result.schema.json")))["required"]).to eq(%w[lineage verdicts extra_commits story])
      expect(described_class.prompt_version).to match(/\A[0-9a-f]{12}\z/)
    end
  end

  it "ships suggested_reviews in the schema only for full runs" do
    topic = create(:topic)
    run = create(:patchset_run, topic: topic)
    %w[full trailer].each do |mode|
      Dir.mktmpdir do |dir|
        described_class.new(run: run, topic: topic, patchsets: [], candidates: [], pairs: [], branches: {},
                            previous: nil, mode: mode).write(dir)
        schema = JSON.parse(File.read(File.join(dir, "result.schema.json")))
        %w[verdicts extra_commits].each do |key|
          item = schema.dig("properties", key, "items")
          expect(item["required"].include?("suggested_reviews")).to be(mode == "full")
          expect(item["properties"].key?("suggested_reviews")).to be(mode == "full")
        end
      end
    end
  end

  it "versions prompt and schema together" do
    version = described_class.prompt_version
    allow(File).to receive(:read).and_call_original
    allow(File).to receive(:read).with(described_class::SCHEMA_PATH).and_return("{}")
    expect(described_class.prompt_version).not_to eq(version)
  end

  it "strips gmail attributions and original message tails" do
    topic = create(:topic)
    create(:message, topic: topic, created_at: 2.days.ago,
           body: "Reply.\nOn Tue, Jan 1, 2025 at 10:00 AM Some Body <s@example.com>\nwrote:\n> q\nKeep.\n-----Original Message-----\nold stuff\n")
    run = create(:patchset_run, topic: topic, status: "running")
    Dir.mktmpdir do |dir|
      described_class.new(run: run, topic: topic, patchsets: [], candidates: [], pairs: [],
                          branches: {}, previous: nil, mode: "full").write(dir)
      text = File.read(File.join(dir, "messages", "001.txt"))
      expect(text).to include("Reply.", "Keep.")
      expect(text).not_to include("wrote:", "On Tue", "old stuff", "Original Message")
    end
  end

  it "leaves out a reply's repeated subject and signatures" do
    topic = create(:topic, title: "Row pattern recognition")
    create(:message, topic: topic, created_at: 2.days.ago, subject: "Re: RE: Row pattern recognition",
                     body: "Looks good.\n\n-- \nJane Doe\nSome Corp\n")
    create(:message, topic: topic, created_at: 1.day.ago, subject: "[PATCH v2] Row pattern recognition", body: "v2 -- now faster\n")
    run = create(:patchset_run, topic: topic, status: "running")
    Dir.mktmpdir do |dir|
      described_class.new(run: run, topic: topic, patchsets: [], candidates: [], pairs: [],
                          branches: {}, previous: nil, mode: "full").write(dir)
      reply = File.read(File.join(dir, "messages", "001.txt"))
      expect(reply).not_to include("Subject:", "Jane Doe", "Some Corp")
      expect(reply).to include("Looks good.")
      expect(File.read(File.join(dir, "messages", "002.txt"))).to include("Subject: [PATCH v2] Row pattern recognition", "v2 -- now faster")
    end
  end

  describe "prompt modes" do
    let(:topic) { create(:topic) }
    let(:run) { create(:patchset_run, topic: topic, status: "running") }

    def readme(mode)
      Dir.mktmpdir do |dir|
        described_class.new(run: run, topic: topic, patchsets: [], candidates: [], pairs: [],
                            branches: {}, previous: nil, mode: mode).write(dir)
        return File.read(File.join(dir, "README.md"))
      end
    end

    before do
      stub_const("Lineage::JobBundle::PROMPT_PATH", Pathname.new(File.join(Dir.mktmpdir, "prompt.md")))
      File.write(Lineage::JobBundle::PROMPT_PATH, <<~MD)
        # Mode {{mode}}
        common
        <!-- trailer full -->
        <!-- trailer -->
        trailer only
        <!-- /trailer -->
        <!-- full -->
        full only
        <!-- /full -->
        judged
        <!-- /trailer full -->
        <!-- lineage -->
        lineage only
        <!-- /lineage -->
        tail
      MD
    end

    it "keeps only the trailer section in trailer mode" do
      expect(readme("trailer")).to eq("# Mode trailer\ncommon\ntrailer only\njudged\ntail\n")
    end

    it "keeps only the full section in full mode" do
      expect(readme("full")).to eq("# Mode full\ncommon\nfull only\njudged\ntail\n")
    end

    it "keeps only the lineage section in lineage mode" do
      expect(readme("lineage")).to eq("# Mode lineage\ncommon\nlineage only\ntail\n")
    end
  end

  def shipped_readme(mode, patchsets)
    topic = create(:topic)
    run = create(:patchset_run, topic: topic, status: "running")
    Dir.mktmpdir do |dir|
      described_class.new(run: run, topic: topic, patchsets: patchsets, candidates: [], pairs: [],
                          branches: {}, previous: nil, mode: mode, base_run: (run if mode == "update"),
                          new_patchset_ids: []).write(dir)
      return File.read(File.join(dir, "README.md"))
    end
  end

  def patchset
    message = create(:message, is_patch_submission: true)
    Lineage::PatchsetEnumerator::Patchset.new(message: message, ordinal: 1, dir: "/x", files: [], parsed: nil,
                                              parse_error: nil, nocfbot: false)
  end

  it "renders the shipped prompt without markers in all modes" do
    judging = %w[trailer full discussion update]
    PatchsetRun::MODES.each do |mode|
      readme = shipped_readme(mode, mode == "discussion" ? [] : [ patchset ])
      expect(readme).not_to include("<!--")
      expect(readme.scan(/\{\{\w+\}\}/).uniq).to eq([ "{{repo_path}}" ])
      expect(readme.include?("## Task 1: lineage")).to be(mode != "discussion")
      expect(readme.include?("## This is an update run")).to be(mode == "update")
      expect(readme.include?("## This thread has no patchsets")).to be(mode == "discussion")
      expect(readme.include?("## Task 2b: commits you found")).to be(%w[full lineage].include?(mode))
      expect(readme.include?("## Task 2: commit verdicts")).to be(judging.include?(mode))
      expect(readme.include?("## Task 3: review coverage")).to be(judging.include?(mode))
      expect(readme.include?("## Task 3b")).to be(mode == "full")
      expect(readme.include?("suggested_reviews")).to be(mode == "full")
      expect(readme.include?("`co_authors`: everyone else")).to be(true)
      expect(readme.include?("- `diffs/`")).to be(true)
      expect(readme.include?("take that as given")).to be(%w[trailer discussion update].include?(mode))
      expect(readme.include?("re-derive, do not copy")).to be(mode != "update")
      expect(readme.include?("## Task 2: commits\n")).to be(mode == "lineage")
      expect(readme.include?("says a patch from it landed")).to be(mode == "lineage")
      expect(readme.include?("part of the job, not optional")).to be(mode == "full")
      expect(readme.include?("For every patchset say")).to be(%w[trailer full lineage].include?(mode))
      expect(readme.include?("For every patchset with `new: true`")).to be(mode == "update")
      expect(readme.include?("The first patchset is `new_series`")).to be(%w[trailer full lineage].include?(mode))
      expect(readme.include?("- A patchset with `parse_error`")).to be(mode != "update")
      expect(readme.include?("- A new patchset with `parse_error`")).to be(mode == "update")
      expect(readme.include?("other_thread")).to be(%w[trailer discussion update].include?(mode))
      expect(readme.include?("other_threads")).to be(%w[trailer discussion update].include?(mode))
      expect(readme.include?("`recheck: true`")).to be(mode == "update")
      expect(readme.include?("[topic:<id>]")).to be(true)
      expect(readme.include?("against the last patchset of")).to be(%w[trailer full update].include?(mode))
    end
  end

  it "renders an update without patchsets as an update of a discussion" do
    readme = shipped_readme("update", [])
    expect(readme).not_to include("<!--")
    expect(readme).to include("## This is an update run", "## This thread has no patchsets", "## Task 2: commit verdicts",
                              "`recheck: true`", "- A new patchset with `parse_error`")
    expect(readme).not_to include("## Task 1: lineage", "against the last patchset of", "re-derive, do not copy")
  end

  it "ships a valid result schema" do
    schema = JSON.parse(File.read(Lineage::JobBundle::SCHEMA_PATH))
    expect(schema["required"]).to eq(%w[lineage verdicts extra_commits story])
    %w[verdicts extra_commits].each do |key|
      expect(schema.dig("properties", key, "items", "required")).to include("suggested_reviews", "co_authors")
    end
  end
end
