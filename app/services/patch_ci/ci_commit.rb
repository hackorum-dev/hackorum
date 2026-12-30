module PatchCi
  # Recognizes the commit CiCommitBuilder puts on top of a patchset. The guard
  # checks what is below it and the builder replaces it, so both have to agree
  # on which commit that is.
  module CiCommit
    STUB_PATH = ".github/workflows/hackorum-ci.yml".freeze
    UPSTREAM_PATH = ".github/workflows/pg-ci.yml".freeze
    SUBJECT = "hackorum CI for ".freeze

    # the last commit of the patchset itself, nil when rev is unknown. Drops
    # one commit at most: a lookalike below ours belongs to the patchset
    def self.patch_head(repo, rev)
      head = repo.rev_parse(rev)
      return nil unless head

      parent = only_parent(repo, head)
      parent && ours?(repo, parent, head) ? parent : head
    end

    # nil when git cannot tell.
    # -z: quoted names would dodge a prefix check. No renames: a rename out of
    # .github must show the old path too. Submodules: a patchset can bring a
    # .gitmodules that hides them from diff
    def self.changed_paths(repo, from, to)
      result = repo.run("diff", "--name-only", "--no-renames", "--ignore-submodules=none", "-z", from, to, "--")
      raise PatchBranches::GitRepo::TimeoutError, result.output if result.timed_out?
      result.stdout.split("\0") if result.success?
    end

    # Commit-message text is not a safe signal: patch emails are untrusted and
    # can contain any line, including a forged trailer. The paths are what
    # counts, plus the subject we write.
    def self.ours?(repo, parent, head)
      log = repo.run("log", "-1", "--format=%s", head)
      raise PatchBranches::GitRepo::TimeoutError, log.output if log.timed_out?
      return false unless log.success? && log.stdout.start_with?(SUBJECT)

      paths = changed_paths(repo, parent, head)
      paths.present? && paths.include?(STUB_PATH) && (paths - [ STUB_PATH, UPSTREAM_PATH ]).empty?
    end
    private_class_method :ours?

    def self.only_parent(repo, head)
      _, *parents = repo.run!("rev-list", "--parents", "-n", "1", head).stdout.split
      parents.first if parents.one?
    end
    private_class_method :only_parent
  end
end
