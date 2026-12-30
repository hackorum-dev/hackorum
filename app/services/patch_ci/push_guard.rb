module PatchCi
  # The last line of defense before a push. Refuses when it cannot verify.
  class PushGuard
    # EraSkipReset matches stored skip reasons against this, so the wording
    # lives in one place - two copies of the string would silently stop
    # matching the moment either side was reworded
    def self.no_era_image_reason(major) = "no era image for pg#{major}"

    GITHUB_REASON = "patchset changes .github outside of pg-ci.yml".freeze
    # from a stricter guard, and from retries that found our own commit on the
    # branch. Never written any more, the planner gives those rows one more check
    OLD_GITHUB_REASON = "patchset touches .github/".freeze

    def initialize(repo, upstream_remote: "postgres")
      @repo = repo
      @upstream_remote = upstream_remote
      @detector = EraDetector.new(repo)
    end

    # nil = safe to push; otherwise the human-readable refusal
    def check(row)
      # free row-state checks first: the planner should never emit these, but
      # this is the last line of defense and must not trust the planner
      return "lineage only row" if row.lineage_only
      return "row not applied" unless row.status == "applied"
      return "row superseded" if row.superseded_by_id.present?

      # the DB row is not evidence the branch exists. A failed push leaves our
      # own commit on it, that one is not the patchset's
      head = CiCommit.patch_head(@repo, row.branch_name)
      return "branch missing from repo" unless head
      return "base sha missing" if row.base_sha.blank?
      return "branch has no commits beyond base" if head == @repo.rev_parse(row.base_sha)

      changed = CiCommit.changed_paths(@repo, row.base_sha, head)
      return "cannot inspect changed paths" if changed.nil?
      return GITHUB_REASON if changed.any? { |path| forbidden?(path) }
      # the diff only covers base..head, a base outside upstream could carry
      # anything
      return "base not on upstream history" unless @repo.upstream_commit?(row.base_sha, remote: @upstream_remote)

      major = @detector.major_for(row.base_sha)
      return "cannot determine pg major of base" unless major
      return self.class.no_era_image_reason(major) unless @detector.supported?(major)

      nil
    end

    private

    # .github itself too: as a symlink or a submodule it has no path below it.
    # pg-ci.yml is fine, our commit deletes it and github runs the workflows of
    # the last commit only
    def forbidden?(path)
      return false if path == CiCommit::UPSTREAM_PATH
      path.split("/", 2).first.tr("A-Z", "a-z") == ".github"
    end
  end
end
