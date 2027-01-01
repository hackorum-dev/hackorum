require "rails_helper"

RSpec.describe Lineage::BundleCompleter do
  COMPLETER_PATCH = "diff --git a/src/backend/x.c b/src/backend/x.c\n--- a/src/backend/x.c\n+++ b/src/backend/x.c\n@@ -1,1 +1,2 @@\n a\n+int x;\n"

  def write_bundle(dir, candidates:)
    FileUtils.mkdir_p(File.join(dir, "patchsets", "002"))
    File.write(File.join(dir, "patchsets", "002", "0001-x.patch"), COMPLETER_PATCH)
    index = { "topic" => { "id" => 1 }, "mode" => "full",
              "patchsets" => [ { "ordinal" => 2, "message_id" => 20, "dir" => "patchsets/002",
                                 "files" => [ "0001-x.patch" ], "parse_error" => nil },
                               { "ordinal" => 3, "message_id" => 30, "dir" => "patchsets/003",
                                 "files" => [], "parse_error" => "Boom" } ],
              "candidates" => candidates }
    File.write(File.join(dir, "index.json"), JSON.pretty_generate(index))
    File.write(File.join(dir, "README.md"), "checkout at `{{repo_path}}`\n")
  end

  it "writes commit diffs, scores and the repo path" do
    Dir.mktmpdir do |root|
      repo = File.join(root, "repo")
      sha = GitFixtureRepo.new(repo).commit(subject: "Add x", files: { "src/backend/x.c" => "a\nint x;\n" })
      dir = File.join(root, "job")
      write_bundle(dir, candidates: [ { "sha" => sha, "origin" => "trailer" } ])

      described_class.new(repo_path: repo).call(dir)

      index = JSON.parse(File.read(File.join(dir, "index.json")))
      expect(index["repo_path"]).to eq(repo)
      expect(index["candidates"].map { |c| c["diff_available"] }).to eq([ true ])
      expect(File.read(File.join(dir, "commits", sha, "message.txt"))).to start_with("Add x")
      expect(File.read(File.join(dir, "commits", sha, "diff.patch"))).to include("+int x;")

      scores = JSON.parse(File.read(File.join(dir, "commit_scores.json")))
      expect(scores.size).to eq(2)
      good = scores.find { |s| s["sha"] == sha && s["message_id"] == 20 }
      expect(good["ordinal"]).to eq(2)
      expect(good["metrics"]["file_jaccard"]).to eq(1.0)
      expect(scores.find { |s| s["sha"] == sha && s["message_id"] == 30 }["metrics"]).to eq("unparsed" => true)
      expect(index["candidates"].first["diffs"].map { |d| d["file"] }).to eq([ "diffs/#{sha}-vs-002.diff" ])
      expect(File.read(File.join(dir, "diffs/#{sha}-vs-002.diff"))).to include("=== src/backend/x.c\n", "++a\n", " +int x;\n")
      expect(File.read(File.join(dir, "README.md"))).to eq("checkout at `#{repo}`\n")
    end
  end

  it "compares patchsets listed in pairs.json" do
    Dir.mktmpdir do |root|
      repo = File.join(root, "repo")
      GitFixtureRepo.new(repo).commit(subject: "x")
      dir = File.join(root, "job")
      write_bundle(dir, candidates: [])
      FileUtils.mkdir_p(File.join(dir, "patchsets", "004"))
      File.write(File.join(dir, "patchsets", "004", "0001-x.patch"), COMPLETER_PATCH.sub("+int x;", "+int y;"))
      index = JSON.parse(File.read(File.join(dir, "index.json")))
      index["patchsets"] << { "ordinal" => 4, "message_id" => 40, "dir" => "patchsets/004", "files" => [ "0001-x.patch" ], "parse_error" => nil }
      File.write(File.join(dir, "index.json"), JSON.generate(index))
      File.write(File.join(dir, "pairs.json"), JSON.generate([
        { "later_message_id" => 40, "earlier_message_id" => 20, "later_ordinal" => 4, "earlier_ordinal" => 2,
          "metrics" => { "file_jaccard" => 1.0, "changed_jaccard" => 0.0 } }
      ]))

      described_class.new(repo_path: repo).call(dir)

      index = JSON.parse(File.read(File.join(dir, "index.json")))
      expect(index["patchsets"].find { |p| p["message_id"] == 40 }["diffs"]).to eq(
        [ { "file" => "diffs/004-vs-002.diff", "changed_lines" => 2, "files_changed" => 1, "files_same" => 0,
            "files_added" => 0, "files_dropped" => 0, "lines" => 10 } ])
      expect(File.read(File.join(dir, "diffs/004-vs-002.diff"))).to include("-+int x;\n++int y;")
    end
  end

  it "fetches a candidate missing from the checkout" do
    Dir.mktmpdir do |root|
      upstream = GitFixtureRepo.new(File.join(root, "upstream"))
      upstream.commit(subject: "base")
      repo = upstream.clone_to(File.join(root, "repo"))
      sha = upstream.commit(subject: "Add x", files: { "src/backend/x.c" => "a\nint x;\n" })
      dir = File.join(root, "job")
      write_bundle(dir, candidates: [ { "sha" => sha, "origin" => "trailer" } ])

      described_class.new(repo_path: repo).call(dir)

      index = JSON.parse(File.read(File.join(dir, "index.json")))
      expect(index["candidates"].first["diff_available"]).to be(true)
      expect(File.read(File.join(dir, "commits", sha, "diff.patch"))).to include("+int x;")
    end
  end

  it "waits for another fetch and does not repeat it" do
    Dir.mktmpdir do |root|
      upstream = GitFixtureRepo.new(File.join(root, "upstream"))
      upstream.commit(subject: "base")
      repo = upstream.clone_to(File.join(root, "repo"))
      sha = upstream.commit(subject: "Add x", files: { "src/backend/x.c" => "a\nint x;\n" })
      dir = File.join(root, "job")
      write_bundle(dir, candidates: [ { "sha" => sha, "origin" => "trailer" } ])
      git = PatchBranches::GitRepo.new(repo)
      allow(PatchBranches::GitRepo).to receive(:new).and_return(git)
      allow(git).to receive(:run).and_call_original

      job = nil
      Triage::Box::Lock.fetch(repo) do
        job = Thread.new { described_class.new(repo_path: repo).call(dir) }
        sleep 0.2
        expect(job).to be_alive
        expect(git).not_to have_received(:run).with("fetch", any_args)
        system("git", "-C", repo, "fetch", "--quiet", exception: true)
      end
      expect(job.value["candidates"].first["diff_available"]).to be(true)
      expect(git).not_to have_received(:run).with("fetch", any_args)
    end
  end

  it "raises when a candidate is still missing after the fetch" do
    Dir.mktmpdir do |root|
      upstream = GitFixtureRepo.new(File.join(root, "upstream"))
      upstream.commit(subject: "base")
      repo = upstream.clone_to(File.join(root, "repo"))
      dir = File.join(root, "job")
      write_bundle(dir, candidates: [ { "sha" => "0" * 40, "origin" => "trailer" } ])

      expect { described_class.new(repo_path: repo).call(dir) }
        .to raise_error(described_class::MissingCommits, /#{"0" * 40}/)
      expect(File.exist?(File.join(dir, "commit_scores.json"))).to be(false)
    end
  end
end
