module PatchCi
  class CiCommitBuilder
    MissingCommittedAt = Class.new(ArgumentError)

    IDENTITY = [ "-c", "user.name=hackorum", "-c", "user.email=git@hackorum.dev",
                 "-c", "maintenance.auto=false", "-c", "gc.auto=0" ].freeze

    STUB_PATH = CiCommit::STUB_PATH
    UPSTREAM_PATH = CiCommit::UPSTREAM_PATH
    REUSABLE = "hackorum-dev/postgres-ci/.github/workflows/patch-ci.yml@main"

    def initialize(worktree)
      @wt = worktree
    end

    # Returns the new head sha and moves branch to it. Fixed identity plus
    # dates derived from the submission time make this deterministic: same
    # branch, same inputs, same committed_at reproduce the same sha, so a
    # re-push is a no-op.
    def build(branch:, base_sha:, on_master:, pg_major:, topic_id:, message_index:,
              committed_at:, slug: nil)
      raise MissingCommittedAt, "committed_at is required for deterministic commits" unless committed_at

      # a refresh re-runs on a branch that may already carry our commit, replace
      # it instead of stacking a second one on top
      @wt.run!("checkout", "--quiet", "--force", "--detach", CiCommit.patch_head(@wt, branch) || branch)
      @wt.run!("clean", "-fdxq")

      # index only: symlinks, .gitignore and .gitattributes of the patchset have
      # no say there, and unlike git rm it leaves .gitmodules alone
      blob = @wt.run!("hash-object", "-w", "--stdin", stdin: stub(
        pg_major: pg_major, topic_id: topic_id, message_index: message_index, base_sha: base_sha, slug: slug
      )).stdout.strip
      @wt.run!("update-index", "--add", "--cacheinfo", "100644,#{blob},#{STUB_PATH}")
      @wt.run!("update-index", "--force-remove", "--", UPSTREAM_PATH)

      @wt.run!(*IDENTITY, "commit", "-q", "-m", message(
        branch: branch, base_sha: base_sha, on_master: on_master, message_index: message_index
      ), env: date_env(committed_at))

      head = @wt.rev_parse("HEAD")
      @wt.run!("branch", "-f", branch, head)
      head
    end

    private

    # slug line only when set: stubs of topics without one must stay
    # byte-identical, or every deterministic sha changes. Quoted, or a slug
    # like "true" or "null" stops being a string.
    def stub(pg_major:, topic_id:, message_index:, base_sha:, slug:)
      yaml = <<~YAML
        name: hackorum patch CI
        on: push
        jobs:
          ci:
            uses: #{REUSABLE}
            permissions:
              contents: write
              packages: write
            with:
              pg_major: #{pg_major}
              topic_id: #{topic_id}
              message_index: #{message_index}
              base_sha: #{base_sha}
      YAML
      yaml += "      slug: \"#{slug}\"\n" if slug.present?
      yaml
    end

    def message(branch:, base_sha:, on_master:, message_index:)
      <<~MSG
        #{CiCommit::SUBJECT}#{branch}

        Hackorum-Base: #{base_sha}
        Hackorum-On-Master: #{on_master ? 'yes' : 'no'}
        Hackorum-Message: #{message_index}
        Hackorum-CI: full
      MSG
    end

    def date_env(committed_at)
      date = committed_at.utc.iso8601
      { "GIT_COMMITTER_DATE" => date, "GIT_AUTHOR_DATE" => date }
    end
  end
end
