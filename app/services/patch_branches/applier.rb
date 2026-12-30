require "fileutils"
require "tmpdir"

module PatchBranches
  class Applier
    AccountingError = Class.new(StandardError)

    IDENTITY = [ "-c", "user.name=hackorum", "-c", "user.email=git@hackorum.dev",
                 "-c", "maintenance.auto=false", "-c", "gc.auto=0" ].freeze

    PATCH_CONFIG = [
      "-c", "core.preloadIndex=false",
      "-c", "core.packedGitWindowSize=32m",
      "-c", "core.packedGitLimit=256m"
    ].freeze

    MAX_WRITTEN_BYTES = 64 * 1024 * 1024
    MIN_PATH_BYTES = 4 * 1024
    MAX_DISTINCT_PATHS = 1_000
    APPLY_BUDGET = 120
    CLEANUP_BUDGET = 30

    PATCH_RLIMITS = {
      rlimit_fsize: [ MAX_WRITTEN_BYTES, MAX_WRITTEN_BYTES ],
      rlimit_as: [ 1024 * 1024 * 1024, 1024 * 1024 * 1024 ]
    }.freeze

    CANDIDATE_PREFIXES = %w[src doc contrib].freeze

    WORKTREE_LOCK_FILES = %w[index.lock HEAD.lock shallow.lock].freeze

    # Lock and resource patterns are paired with filesystem/exit-code checks so
    # untrusted paths (including quoted paths with newlines) cannot spoof them.
    PREVIOUS_REBASE_RE = /\Afatal: previous rebase directory [^\n]+ still exists but mbox given\.?\z/
    LOCK_STDERR_PATTERNS = [
      /\A(?:fatal|error): Unable to create '.+\.lock': File exists\.?\z/,
      /\Afatal: could not lock config file .+: File exists\.?\z/,
      /\Afatal: unable to write index file\z/,
      /\AAnother git process seems to be running in this repository\b/
    ].freeze
    REF_LOCK_STDERR_RE = /\A(?:fatal|error): (?:update_ref failed for ref '[^']+': )?cannot lock ref '[^']+': (?:Unable to create '.+\.lock': File exists\.?|failed to lock|is at [0-9a-f]+ but expected [0-9a-f]+)\z/

    RESOURCE_STDERR_PATTERNS = [
      /\Afatal: .*out of memory\b/i,
      /\A(?:fatal|error): .+: Cannot allocate memory\z/i,
      /\Afatal: (?:malloc failed|cannot allocate memory|mmap failed|pthread_create failed|memory exhausted)\b/i,
      /\A(?:fatal|error): unable to create thread: [^\n:]+\z/i,
      /\Afatal: .*file size limit exceeded/i
    ].freeze

    Result = Struct.new(:success, :output, :conflict_files, :failed_patch, :infra, :empty,
                        :resource_error, :worktree_dirty, keyword_init: true) do
      def success?
        success
      end

      # true when the failure says nothing about the patch, so no caller may
      # store it as a verdict on one
      def infra?
        !!infra
      end

      # applied without changing anything - terminal, unlike a conflict: no
      # later master makes an unreadable patch readable or an upstreamed one new
      def empty_result?
        !!empty
      end

      # timeout, written-output / binary cap, or git resource limit failure:
      # neither an infra refusal nor a merge conflict
      def resource_error?
        !!resource_error
      end

      def worktree_dirty?
        !!worktree_dirty
      end
    end

    # what an empty result means, told apart by what git made of the hunks
    NO_DIFF_CONTENT = "series produced no commits (nothing git could read as a diff)".freeze
    UNSUPPORTED_FORMAT = "unsupported patch format (git read no hunks, e.g. a context diff)".freeze
    ALREADY_IN_BASE = "patch applies but changes nothing - already in the base".freeze

    CONTENT_TRANSFER_ENCODING_LINE = /\AContent-Transfer-Encoding:[ \t]*(?:base64|quoted-printable)(?:[^a-zA-Z0-9_-]|\z)/i
    CONTENT_TRANSFER_ENCODING_FOLDED = /\AContent-Transfer-Encoding:[ \t]*\z/i
    FOLDED_ENCODING_VALUE = /\A[ \t]+(?:base64|quoted-printable)(?:[^a-zA-Z0-9_-]|\z)/i

    def initialize(worktree, repo: nil)
      @wt = worktree
      @repo = repo
    end

    # Applies patch_files (sorted) on top of base_sha. On success points
    # branch_name at the result. The worktree is always left clean.
    # committed_at backdates the commits (submission time instead of run
    # time), which also makes re-applied commits reproduce the same sha.
    def apply(base_sha, patch_files, branch_name, committed_at: nil, initial_prep: true)
      @stamp_env = commit_date_env(committed_at)
      @outer_deadline = GitRepo.current_deadline
      @git_started = !initial_prep
      @worktree_dirty = false

      GitRepo.with_deadline(APPLY_BUDGET) do
        result = apply_series(base_sha, patch_files)

        if !result.success? && !result.infra? && !result.resource_error? && !result.empty_result? &&
           missing_path_failure?(result.output)
          prefix = detect_prefix(patch_files, base_sha)
          result = apply_series(base_sha, patch_files, directory: "#{prefix}/") if prefix
        end

        unless result.success?
          @wt.run("branch", "-D", branch_name) unless @worktree_dirty
          result.worktree_dirty = true if @worktree_dirty
          return result
        end

        # Content, not commit shas. git reports "Applied patch cleanly" both for a
        # format it cannot read and for a patch already present in the base, and
        # the bare-diff path commits that nothing with --allow-empty. The commit
        # sha differs from the base either way, so a sha comparison called it
        # applied and the branch went out carrying an empty commit - which CI then
        # reports as a pass for a patchset it never tested.
        diff_res = @wt.run("diff", "--quiet", base_sha, "HEAD")
        if diff_res.timed_out?
          cleanup_and_record_dirty!
          return resource_error_result("git diff timed out", failed_patch: nil)
        end

        if diff_res.success?
          @wt.run("branch", "-D", branch_name)
          return Result.new(success: false, empty: true, conflict_files: [],
                            output: empty_reason(patch_files), worktree_dirty: @worktree_dirty)
        end

        @wt.run!("branch", "-f", branch_name, "HEAD")
        result.worktree_dirty = true if @worktree_dirty
        result
      end
    rescue GitRepo::TimeoutError, AccountingError => e
      cleanup_and_record_dirty!
      resource_error_result(e.message)
    end

    # Dedicated 30s cleanup budget outside apply/message budgets so exhausting
    # an apply budget never starves cleanup. Returns true if the worktree is
    # clean and usable, false if cleanup and recreation both failed.
    def cleanup
      GitRepo.with_independent_budget(CLEANUP_BUDGET) do
        remove_worktree_state!
        reset_res = @wt.run("reset", "--hard", "--quiet")
        clean_res = reset_res.success? ? @wt.run("clean", "-fdxq") : nil
        return true if reset_res.success? && clean_res.success?

        recreate_worktree!
      end
    rescue StandardError
      false
    end

    private

    def outer_budget_exhausted?
      !@outer_deadline.nil? && GitRepo.monotonic_now >= @outer_deadline
    end

    def cleanup_and_record_dirty!
      @worktree_dirty = true unless cleanup
    end

    def remove_worktree_state!
      git_dir = worktree_git_dir
      return unless git_dir && File.directory?(git_dir)

      WORKTREE_LOCK_FILES.each do |name|
        path = File.join(git_dir, name)
        File.unlink(path) if File.exist?(path) || File.symlink?(path)
      rescue Errno::ENOENT, SystemCallError
        nil
      end

      rebase_dir = File.join(git_dir, "rebase-apply")
      FileUtils.rm_rf(rebase_dir) if File.exist?(rebase_dir)
    end

    def worktree_git_dir
      dir = PatchCi::RepoRecovery.git_dir_for(@wt.dir)
      return dir if dir

      result = @wt.run("rev-parse", "--git-dir")
      return nil unless result.success?
      File.expand_path(result.stdout.strip, @wt.dir)
    end

    def recreate_worktree!
      return false unless @repo

      @repo.ensure_worktree!(@wt.dir, force_recreate: true)
      true
    rescue StandardError
      false
    end

    def empty_reason(patch_files)
      stats = patch_files.filter_map do |file|
        res = @wt.run(*PATCH_CONFIG, "apply", "--numstat", "--", file, rlimits: PATCH_RLIMITS)
        raise GitRepo::TimeoutError, res.output if res.timed_out?
        raise AccountingError, res.output if !res.success? && resource_limit_failure?(res, cmd: :apply)
        res if res.success?
      end
      return NO_DIFF_CONTENT if stats.empty?
      return UNSUPPORTED_FORMAT if stats.all? { |result| zero_lines?(result) }
      ALREADY_IN_BASE
    end

    def zero_lines?(result)
      lines = result.stdout.lines
      lines.any? && lines.all? { |line| line.start_with?("0\t0\t") }
    end

    def apply_series(base_sha, patch_files, directory: nil)
      prep_err = reset_to(base_sha)
      if prep_err
        @worktree_dirty = true
        if !@git_started && !outer_budget_exhausted?
          return Result.new(success: false, infra: true, worktree_dirty: true,
                            conflict_files: [], output: prep_err)
        end
        return resource_error_result(prep_err)
      end

      @git_started = true
      written_bytes = 0
      split_patch_count = 0
      binary_scanner = BinaryPatchScanner.new(limit: PatchsetExtractor::MAX_BINARY_PAYLOAD_BYTES,
                                              deadline: GitRepo.current_deadline)

      patch_files.each do |file|
        if mbox?(file)
          res, written_bytes, split_patch_count = apply_mbox_file(
            file, directory: directory, written_bytes: written_bytes,
            split_patch_count: split_patch_count, binary_scanner: binary_scanner
          )
        else
          split_patch_count += 1
          if split_patch_count > PatchsetExtractor::MAX_PATCHES
            cleanup_and_record_dirty!
            return resource_error_result("patch count exceeds limit of #{PatchsetExtractor::MAX_PATCHES}",
                                         failed_patch: File.basename(file))
          end

          res, written_bytes = apply_bare_file(
            file, directory: directory, written_bytes: written_bytes,
            binary_scanner: binary_scanner
          )
        end

        return res if res
      end

      note = directory ? "applied with --directory=#{directory}" : ""
      Result.new(success: true, output: note, conflict_files: [], worktree_dirty: @worktree_dirty)
    end

    def apply_mbox_file(file, directory:, written_bytes:, split_patch_count:, binary_scanner:)
      return [ unsupported_result(file), written_bytes, split_patch_count ] if context_diff?(file)

      Dir.mktmpdir("mailsplit") do |split_dir|
        split_res = @wt.run(*PATCH_CONFIG, "mailsplit", "-b", "-o#{split_dir}", "--", file,
                            rlimits: PATCH_RLIMITS)
        unless split_res.success?
          return [ classify_git_failure(split_res, file, cmd: :mailsplit), written_bytes, split_patch_count ]
        end

        split_files = Dir.children(split_dir).sort.map { |name| File.join(split_dir, name) }
        split_patch_count += [ split_files.size, 1 ].max
        if split_patch_count > PatchsetExtractor::MAX_PATCHES
          cleanup_and_record_dirty!
          return [
            resource_error_result("patch count (#{split_patch_count}) exceeds limit of #{PatchsetExtractor::MAX_PATCHES}",
                                  failed_patch: File.basename(file)),
            written_bytes, split_patch_count
          ]
        end

        dir_args = directory ? [ "--directory=#{directory}" ] : []

        split_files.each do |split_msg|
          msg_out = File.join(split_dir, "mailinfo.msg")
          patch_out = File.join(split_dir, "mailinfo.patch")
          info_res = @wt.run(*PATCH_CONFIG, "mailinfo", msg_out, patch_out,
                             stdin_file: split_msg, rlimits: PATCH_RLIMITS)
          unless info_res.success?
            return [ classify_git_failure(info_res, file, cmd: :mailinfo), written_bytes, split_patch_count ]
          end

          if File.exist?(patch_out) && File.size(patch_out) > 0
            return [ unsupported_result(file), written_bytes, split_patch_count ] if context_diff?(patch_out)

            begin
              binary_scanner.scan_file(patch_out)
            rescue BinaryPatchScanner::Error => e
              cleanup_and_record_dirty!
              return [ resource_error_result(e.message, failed_patch: File.basename(file)),
                       written_bytes, split_patch_count ]
            end

            copy_err = check_copy_from_limit(patch_out, directory: directory, written_bytes: written_bytes)
            if copy_err
              cleanup_and_record_dirty!
              return [ resource_error_result(copy_err, failed_patch: File.basename(file)),
                       written_bytes, split_patch_count ]
            end
          end

          before_head = @wt.rev_parse("HEAD")
          raise AccountingError, "failed to resolve HEAD before apply" if before_head.nil?

          am_res = @wt.run(*IDENTITY, *PATCH_CONFIG, "am", "--patch-format=mbox", "--3way",
                           "--empty=drop", "--whitespace=nowarn", *dir_args, "--", split_msg,
                           env: @stamp_env, rlimits: PATCH_RLIMITS)
          unless am_res.success?
            return [ classify_git_failure(am_res, file, cmd: :am), written_bytes, split_patch_count ]
          end

          after_head = @wt.rev_parse("HEAD")
          raise AccountingError, "failed to resolve HEAD after apply" if after_head.nil?

          if after_head != before_head
            written_bytes += committed_written_bytes(before_head, after_head)
            if written_bytes > MAX_WRITTEN_BYTES
              cleanup_and_record_dirty!
              return [
                resource_error_result("patchset written output (#{written_bytes} bytes) exceeds limit of #{MAX_WRITTEN_BYTES} bytes",
                                      failed_patch: File.basename(file)),
                written_bytes, split_patch_count
              ]
            end
          end
        end
      end

      [ nil, written_bytes, split_patch_count ]
    end

    def apply_bare_file(file, directory:, written_bytes:, binary_scanner:)
      return [ unsupported_result(file), written_bytes ] if context_diff?(file)
      return [ unsupported_result(file), written_bytes ] if encoded_mail?(file)

      begin
        binary_scanner.scan_file(file)
      rescue BinaryPatchScanner::Error => e
        cleanup_and_record_dirty!
        return [ resource_error_result(e.message, failed_patch: File.basename(file)), written_bytes ]
      end

      copy_err = check_copy_from_limit(file, directory: directory, written_bytes: written_bytes)
      if copy_err
        cleanup_and_record_dirty!
        return [ resource_error_result(copy_err, failed_patch: File.basename(file)), written_bytes ]
      end

      dir_args = directory ? [ "--directory=#{directory}" ] : []
      before_head = @wt.rev_parse("HEAD")
      raise AccountingError, "failed to resolve HEAD before apply" if before_head.nil?

      result = @wt.run(*PATCH_CONFIG, "apply", "--3way", "--whitespace=nowarn", *dir_args, "--", file,
                       rlimits: PATCH_RLIMITS)
      unless result.success?
        lock_present = lock_file_present?
        if !result.killed? && !lock_contention?(result.stderr, cmd: :apply, lock_present: lock_present) &&
           !resource_limit_failure?(result, cmd: :apply) && no_valid_patches?(result)
          return [ nil, written_bytes ] if hunkless?(file)

          output = "#{result.stderr}\nunsupported patch format (not a unified diff): #{File.basename(file)}"
          cleanup_and_record_dirty!
          return [ Result.new(success: false, output: output, conflict_files: [],
                              failed_patch: File.basename(file), empty: true,
                              worktree_dirty: @worktree_dirty), written_bytes ]
        end

        return [ classify_git_failure(result, file, cmd: :apply, lock_present: lock_present), written_bytes ]
      end

      add_res = @wt.run("add", "-A")
      unless add_res.success?
        return [ classify_git_failure(add_res, file, cmd: :add), written_bytes ]
      end

      commit_res = @wt.run(*IDENTITY, "commit", "-q", "--allow-empty",
                           "-m", "Apply #{File.basename(file)}", env: @stamp_env)
      unless commit_res.success?
        return [ classify_git_failure(commit_res, file, cmd: :commit), written_bytes ]
      end

      after_head = @wt.rev_parse("HEAD")
      raise AccountingError, "failed to resolve HEAD after apply" if after_head.nil?

      if after_head != before_head
        written_bytes += committed_written_bytes(before_head, after_head)
        if written_bytes > MAX_WRITTEN_BYTES
          cleanup_and_record_dirty!
          return [
            resource_error_result("patchset written output (#{written_bytes} bytes) exceeds limit of #{MAX_WRITTEN_BYTES} bytes",
                                  failed_patch: File.basename(file)),
            written_bytes
          ]
        end
      end

      [ nil, written_bytes ]
    end

    def unsupported_result(file)
      cleanup_and_record_dirty!
      Result.new(
        success: false,
        output: "#{UNSUPPORTED_FORMAT}: #{File.basename(file)}",
        conflict_files: [],
        failed_patch: File.basename(file),
        infra: false,
        empty: true,
        worktree_dirty: @worktree_dirty
      )
    end

    def classify_git_failure(git_result, file, cmd: nil, lock_present: nil)
      stderr = git_result.stderr.to_s
      output = git_result.output
      lock_present = lock_file_present? if lock_present.nil?
      cleanup_and_record_dirty!

      if lock_contention?(stderr, cmd: cmd, lock_present: lock_present) ||
         (cmd == :am && previous_rebase_dir?(git_result))
        return Result.new(
          success: false,
          output: output,
          conflict_files: [],
          failed_patch: File.basename(file),
          infra: true,
          worktree_dirty: @worktree_dirty
        )
      end

      if resource_limit_failure?(git_result, cmd: cmd)
        return resource_error_result(output.presence || "git command terminated by resource limit",
                                     failed_patch: File.basename(file))
      end

      Result.new(
        success: false,
        output: output,
        conflict_files: parse_conflict_files(output),
        failed_patch: File.basename(file),
        infra: false,
        empty: output.include?(UNSUPPORTED_FORMAT),
        worktree_dirty: @worktree_dirty
      )
    end

    def resource_error_result(output, failed_patch: nil)
      Result.new(
        success: false,
        output: output,
        conflict_files: [],
        failed_patch: failed_patch,
        infra: false,
        empty: false,
        resource_error: true,
        worktree_dirty: @worktree_dirty
      )
    end

    def previous_rebase_dir?(git_result)
      return false unless git_result.exitstatus == 128 && git_result.stdout.to_s.empty?

      PREVIOUS_REBASE_RE.match?(git_result.stderr.to_s.strip)
    end

    def lock_contention?(stderr, cmd: nil, lock_present: false)
      return false unless lock_present

      allow_ref_lock = !%i[apply mailsplit mailinfo].include?(cmd)
      stderr.to_s.each_line.any? do |raw_line|
        line = raw_line.delete_suffix("\n").delete_suffix("\r")
        LOCK_STDERR_PATTERNS.any? { |re| re.match?(line) } ||
          (allow_ref_lock && REF_LOCK_STDERR_RE.match?(line))
      end
    end

    def lock_file_present?
      dirs = []
      wt_git = worktree_git_dir
      dirs << wt_git if wt_git && File.directory?(wt_git)
      repo_git = @repo && PatchCi::RepoRecovery.git_dir_for(@repo.dir)
      dirs << repo_git if repo_git && File.directory?(repo_git) && !dirs.include?(repo_git)
      if wt_git && File.file?(File.join(wt_git, "commondir"))
        common = File.expand_path(File.read(File.join(wt_git, "commondir")).strip, wt_git)
        dirs << common if File.directory?(common) && !dirs.include?(common)
      end

      dirs.any? do |dir|
        Dir.glob(File.join(dir, "*.lock")).any? ||
          Dir.glob(File.join(dir, "refs", "**", "*.lock")).any?
      end
    rescue SystemCallError
      false
    end

    def am_patch_failed?(stdout)
      stdout.to_s.each_line.any? { |line| line.start_with?("Patch failed at ") }
    end

    def resource_limit_failure?(result, cmd: nil)
      return true if result.timed_out? || result.signaled?
      return true if result.exitstatus && result.exitstatus > 128
      return false if cmd == :apply && result.exitstatus == 1
      return false if cmd == :am && am_patch_failed?(result.stdout)

      result.stderr.to_s.each_line.any? do |raw_line|
        line = raw_line.delete_suffix("\n").delete_suffix("\r")
        RESOURCE_STDERR_PATTERNS.any? { |re| re.match?(line) }
      end
    end

    # Pre-apply check: sums sizes of all "copy from" source files (and any 2nd+
    # "rename from" of the same source) in the worktree (floor MIN_PATH_BYTES
    # per path) after unquoting git C-quoted paths and applying --directory.
    def check_copy_from_limit(patch_path, directory:, written_bytes:)
      copied_bytes = 0
      seen_renames = Set.new
      wt_root = File.expand_path(@wt.dir)
      wt_prefix = wt_root.end_with?("/") ? wt_root : "#{wt_root}/"
      dir_prefix = directory ? "#{directory.delete_suffix('/')}/" : nil

      File.foreach(patch_path, encoding: "BINARY") do |raw_line|
        # git stops reading the path at the first CR byte
        line = raw_line.delete_suffix("\n").split("\r", 2).first.to_s
        if line.start_with?("copy from ")
          kind = :copy
          raw_path = line.byteslice(10..-1)
        elsif line.start_with?("rename from ")
          kind = :rename
          raw_path = line.byteslice(12..-1)
        else
          next
        end

        path = unquote_git_path(raw_path)
        return "unparseable quoted copy-from path in patch" if path.nil?

        rel = dir_prefix ? "#{dir_prefix}#{path}" : path
        full = resolve_worktree_path(wt_root, wt_prefix, rel)
        key = full || rel
        if kind == :rename && seen_renames.add?(key)
          next
        end

        size = full ? worktree_file_size(full) : 0
        copied_bytes += [ size, MIN_PATH_BYTES ].max
        if written_bytes + copied_bytes > MAX_WRITTEN_BYTES
          return "patchset copy-from size (#{written_bytes + copied_bytes} bytes) exceeds limit of #{MAX_WRITTEN_BYTES} bytes"
        end
      end
      nil
    end

    def resolve_worktree_path(wt_root, wt_prefix, rel)
      return nil if rel.include?("\0")

      # Join with wt_root before expand_path so leading "~/" is never expanded
      # to the process home directory.
      full = File.expand_path(File.join(wt_root, rel))
      return nil unless full.start_with?(wt_prefix)

      full
    rescue ArgumentError
      nil
    end

    def worktree_file_size(full)
      File.lstat(full).size
    rescue SystemCallError
      0
    end

    # Unquotes git C-quoted paths including 3-digit octal escapes. Returns nil
    # if a quoted path is malformed or contains a NUL byte.
    def unquote_git_path(raw)
      unless raw.start_with?('"')
        return raw.include?("\0") ? nil : raw
      end
      return nil unless raw.bytesize >= 2 && raw.end_with?('"')

      out = +"".b
      i = 1
      limit = raw.bytesize - 1
      while i < limit
        byte = raw.getbyte(i)
        if byte == 34 || byte == 0 # unescaped '"' before end or raw NUL
          return nil
        elsif byte == 92 # '\\'
          i += 1
          return nil if i >= limit

          esc = raw.getbyte(i)
          case esc
          when 92 then out << "\\"
          when 34 then out << '"'
          when 97 then out << "\a"
          when 98 then out << "\b"
          when 102 then out << "\f"
          when 110 then out << "\n"
          when 114 then out << "\r"
          when 116 then out << "\t"
          when 118 then out << "\v"
          when 48..51 # '0'..'3' -> 3-digit octal
            return nil if i + 2 >= limit
            d1 = raw.getbyte(i + 1)
            d2 = raw.getbyte(i + 2)
            return nil unless (48..55).cover?(d1) && (48..55).cover?(d2)
            val = ((esc - 48) << 6) | ((d1 - 48) << 3) | (d2 - 48)
            return nil if val.zero?
            out << val.chr(Encoding::BINARY)
            i += 2
          else
            return nil
          end
        else
          out << byte.chr(Encoding::BINARY)
        end
        i += 1
      end
      out
    end

    # Post-apply written output accounting: sums blob sizes of added, modified,
    # or type-changed paths (--no-renames), counting at least 4 KiB per tree
    # entry (not deduplicated by blob SHA). Fails closed on any accounting error.
    def committed_written_bytes(before_head, after_head)
      tree_res = @wt.run("diff-tree", "-r", "--no-commit-id", "--no-renames",
                         "--diff-filter=AMT", "-z", before_head, after_head)
      raise GitRepo::TimeoutError, tree_res.output if tree_res.timed_out?
      raise AccountingError, "written-output diff-tree failed: #{tree_res.output}" unless tree_res.success?

      entries = tree_res.stdout.split("\0")
      blob_shas = []
      gitlink_count = 0

      i = 0
      while i < entries.size
        meta = entries[i]
        i += 2 # meta + path
        next unless meta.start_with?(":")

        parts = meta.split(" ")
        dst_mode = parts[1]
        dst_sha = parts[3]
        if dst_mode == "160000" || dst_sha.nil? || dst_sha.match?(/\A0+\z/)
          gitlink_count += 1
        else
          blob_shas << dst_sha
        end
      end

      total = gitlink_count * MIN_PATH_BYTES
      return total if blob_shas.empty?

      sizes = blob_sizes(blob_shas.uniq)
      blob_shas.each do |sha|
        size = sizes.fetch(sha) { raise AccountingError, "missing blob size for #{sha}" }
        total += [ size, MIN_PATH_BYTES ].max
      end
      total
    end

    def blob_sizes(unique_shas)
      sizes = {}
      unique_shas.each_slice(1000) do |slice|
        res = @wt.run("cat-file", "--batch-check=%(objectname) %(objectsize)",
                      stdin: slice.join("\n") + "\n")
        raise GitRepo::TimeoutError, res.output if res.timed_out?
        raise AccountingError, "written-output cat-file failed: #{res.output}" unless res.success?

        res.stdout.each_line do |line|
          sha, size = line.split(" ", 2)
          sizes[sha] = size.to_i if sha && size && size.match?(/\A\d+\s*\z/)
        end
      end
      sizes
    end

    # "sha1 information is lacking" is git am's wording for the same problem:
    # the path is unknown, so the 3-way fallback cannot build a base tree.
    def missing_path_failure?(output)
      str = output.to_s
      str.include?("does not exist in index") ||
        str.include?("No such file or directory") ||
        str.include?("sha1 information is lacking")
    end

    # Patches generated from a subtree (e.g. paths like backend/foo.c instead
    # of src/backend/foo.c) can be fixed by git's --directory option. A prefix
    # qualifies when every path from the patchset is missing at base_sha as-is
    # but present under the prefix; only an unambiguous single match counts.
    def detect_prefix(patch_files, base_sha)
      paths = patchset_paths(patch_files)
      return nil if paths.nil? || paths.empty?
      return nil unless @wt.blob_shas(base_sha, paths).empty?

      qualifying = CANDIDATE_PREFIXES.select do |prefix|
        prefixed = paths.map { |p| "#{prefix}/#{p}" }
        @wt.blob_shas(base_sha, prefixed).size == paths.size
      end
      qualifying.size == 1 ? qualifying.first : nil
    end

    # Linear-time line-by-line path extraction. Returns nil if more than
    # MAX_DISTINCT_PATHS distinct paths are declared (skipping prefix detection).
    def patchset_paths(patch_files)
      all_paths = Set.new

      patch_files.each do |file|
        diff_git_seen = false
        plus_paths = Set.new
        extra_distinct = 0
        line_count = 0

        File.foreach(file, encoding: "BINARY") do |raw_line|
          line_count += 1
          if (line_count & 255).zero? && GitRepo.budget_exhausted?
            raise GitRepo::TimeoutError, "apply budget exhausted during path scan"
          end

          line = raw_line.delete_suffix("\n").delete_suffix("\r")
          if line.start_with?("diff --git a/")
            path = extract_diff_git_b_path(line)
            if path
              diff_git_seen = true
              all_paths << path
              return nil if all_paths.size > MAX_DISTINCT_PATHS
            end
          elsif !diff_git_seen && line.start_with?("+++ ")
            raw = line.byteslice(4..-1)
            tab = raw.index("\t")
            raw = raw.byteslice(0, tab) if tab
            slash = raw.index("/")
            if slash
              stripped = raw.byteslice((slash + 1)..-1)
              if !stripped.empty? && plus_paths.add?(stripped) && !all_paths.include?(stripped)
                extra_distinct += 1
                return nil if all_paths.size + extra_distinct > MAX_DISTINCT_PATHS
              end
            end
          end
        end

        unless diff_git_seen
          all_paths.merge(plus_paths)
          return nil if all_paths.size > MAX_DISTINCT_PATHS
        end
      end

      all_paths.to_a
    end

    def extract_diff_git_b_path(line)
      rest = line.byteslice(11..-1)
      if rest && rest.bytesize >= 7 && rest.start_with?("a/") && (rest.bytesize - 5).even?
        path_len = (rest.bytesize - 5) / 2
        if rest.byteslice(2 + path_len, 3) == " b/"
          a_path = rest.byteslice(2, path_len)
          b_path = rest.byteslice(5 + path_len, path_len)
          return b_path if a_path == b_path
        end
      end
      idx = line.rindex(" b/")
      return nil unless idx && idx > 11
      path = line.byteslice((idx + 3)..-1)
      path.empty? ? nil : path
    end

    # Returns nil on success, or an error string on failure.
    def reset_to(sha)
      return "worktree cleanup failed" unless cleanup

      checkout = @wt.run("checkout", "--quiet", "--force", "--detach", sha)
      return checkout.output.presence || "git checkout failed" unless checkout.success?

      clean = @wt.run("clean", "-fdxq")
      return clean.output.presence || "git clean failed" unless clean.success?

      nil
    end

    def commit_date_env(committed_at)
      return {} unless committed_at

      date = committed_at.iso8601
      # author dates in mbox patches come from the email and win over the
      # env var; bare-diff synthetic commits get both
      { "GIT_COMMITTER_DATE" => date, "GIT_AUTHOR_DATE" => date }
    end

    # context hunks and no unified ones. Both markers present means a unified
    # diff quoting something that looks like a context header, and git reads
    # those hunks fine.
    def context_diff?(file)
      has_context = false
      File.foreach(file, encoding: "BINARY") do |line|
        return false if line.start_with?("@@ -")
        has_context = true if line.start_with?("***************")
      end
      has_context
    end

    def no_valid_patches?(result)
      result.output.include?("No valid patches in input")
    end

    def encoded_mail?(file)
      prev_minus = false
      expect_cte_fold = false
      File.foreach(file, encoding: "BINARY") do |raw_line|
        line = raw_line.delete_suffix("\n").delete_suffix("\r")
        return false if line.start_with?("diff --git ", "Index: ")
        return false if prev_minus && line.start_with?("+++ ")

        if expect_cte_fold
          return true if FOLDED_ENCODING_VALUE.match?(line)
          expect_cte_fold = line.start_with?(" ", "\t") && line.strip.empty?
        end

        prev_minus = line.start_with?("--- ")
        return true if CONTENT_TRANSFER_ENCODING_LINE.match?(line)
        expect_cte_fold = true if CONTENT_TRANSFER_ENCODING_FOLDED.match?(line)
      end
      false
    end

    def hunkless?(file)
      File.foreach(file, encoding: "BINARY") do |line|
        return false if line.start_with?("@@ -", "***************")
      end
      true
    end

    def mbox?(file)
      PatchsetExtractor.mbox_content?(File.read(file, 8192, encoding: "BINARY").to_s)
    end

    def parse_conflict_files(output)
      files = []
      output.to_s.each_line do |raw_line|
        line = raw_line.delete_suffix("\n").delete_suffix("\r")
        if line.start_with?("Applied patch to '") && line.end_with?("' with conflicts.")
          files << line.byteslice(18...-17)
        elsif line.start_with?("CONFLICT (") && (idx = line.index("): Merge conflict in "))
          files << line.byteslice((idx + 21)..-1).strip
        elsif line.start_with?("CONFLICT (modify/delete): ") && (idx = line.index(" deleted in "))
          files << line.byteslice(26...idx)
        elsif line.start_with?("error: patch failed: ")
          rest = line.byteslice(21..-1)
          colon = rest.rindex(":")
          if colon && rest.byteslice((colon + 1)..-1).match?(/\A\d+\z/)
            files << rest.byteslice(0, colon)
          end
        elsif line.start_with?("error: ")
          rest = line.byteslice(7..-1)
          [
            ": patch does not apply",
            ": does not exist in index",
            ": already exists in index",
            ": already exists in working directory"
          ].each do |marker|
            if (idx = rest.index(marker))
              files << rest.byteslice(0, idx)
              break
            end
          end
        end
      end
      files.uniq
    end
  end
end
