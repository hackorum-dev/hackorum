require "fileutils"
require "json"

module Lineage
  # git half of a bundle: candidate diffs, commit-vs-patchset metrics, repo path
  class BundleCompleter
    # candidates are upstream commits: one still missing after a fetch means a
    # broken checkout, not a commit the LLM should judge blind
    MissingCommits = Class.new(StandardError)

    def initialize(repo_path:)
      @repo_path = repo_path.to_s
    end

    def call(dir)
      index = JSON.parse(File.read(File.join(dir, "index.json")))
      repo = PatchBranches::GitRepo.new(@repo_path)
      ensure_commits!(repo, index["candidates"].map { |c| c["sha"] })
      diffs = CommitDiff.new(repo)
      parsed = index["patchsets"].to_h { |p| [ p["message_id"], parse(dir, p) ] }
      helper = HelperDiffs.new(dir: dir, patchsets: index["patchsets"], parsed: parsed)
      scores = []
      index["candidates"].each do |c|
        entry = diffs.fetch(c["sha"])
        c["diff_available"] = entry.available
        write_commit(dir, entry) if entry.available
        mine = index["patchsets"].map do |p|
          ps = parsed[p["message_id"]]
          { "sha" => c["sha"], "message_id" => p["message_id"], "ordinal" => p["ordinal"],
            "metrics" => entry.available && ps ? DiffMetrics.compare(ps, entry.parsed) : TriangleBuilder::UNPARSED }
        end
        scores.concat(mine)
        list = entry.available ? helper.commit(c["sha"], entry.parsed, mine) : []
        c["diffs"] = list if list.any?
      end
      pairs_path = File.join(dir, "pairs.json")
      by_later = File.exist?(pairs_path) ? helper.patchsets(JSON.parse(File.read(pairs_path))) : {}
      index["patchsets"].each { |p| p["diffs"] = by_later[p["message_id"]] if by_later.key?(p["message_id"]) }
      index["repo_path"] = @repo_path
      File.write(File.join(dir, "index.json"), JSON.pretty_generate(index))
      File.write(File.join(dir, "commit_scores.json"), JSON.generate(scores))
      readme = File.join(dir, "README.md")
      File.write(readme, File.read(readme).gsub("{{repo_path}}") { @repo_path })
      index
    end

    private

    def ensure_commits!(repo, shas)
      missing = shas.reject { |sha| repo.rev_parse(sha) }
      return if missing.empty?

      Triage::Box::Lock.fetch(@repo_path) do
        # another worker may have fetched while this one waited
        missing = missing.reject { |sha| repo.rev_parse(sha) }
        next if missing.empty?

        fetch = repo.run("fetch", "--quiet")
        missing = missing.reject { |sha| repo.rev_parse(sha) }
        next if missing.empty?

        raise MissingCommits, "#{missing.join(', ')} not in #{@repo_path} after fetch#{": #{fetch.output}" unless fetch.success?}"
      end
    end

    def parse(dir, p)
      return nil if p["parse_error"] || p["files"].empty?
      DiffParser.parse_files(p["files"].map { |f| File.join(dir, p["dir"], f) })
    end

    def write_commit(dir, entry)
      cdir = File.join(dir, "commits", entry.sha)
      FileUtils.mkdir_p(cdir)
      File.write(File.join(cdir, "message.txt"), entry.message_text)
      File.binwrite(File.join(cdir, "diff.patch"), entry.diff_text)
    end
  end
end
