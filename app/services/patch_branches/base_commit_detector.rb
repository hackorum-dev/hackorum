module PatchBranches
  class BaseCommitDetector
    Detection = Struct.new(:sha, :source, keyword_init: true)

    HISTORY_LIMIT = 3000
    HISTORY_DEADLINE = 30
    MAX_DISTINCT_PATHS = 1_000

    BASE_COMMIT_LINE = /\Abase-commit:[ \t]*([0-9a-f]{40})[ \t]*\z/
    INDEX_LINE = /\Aindex ([0-9a-f]+)\.\./

    def initialize(repo, patch_files, submission_date: nil)
      @repo = repo
      @patch_files = patch_files
      @submission_date = submission_date
    end

    def detect
      return nil if @patch_files.empty?

      from_base_line || from_blob_hashes || from_submission_date
    end

    private

    def from_base_line
      [ @patch_files.first, @patch_files.last ].uniq.each do |file|
        sha_candidate = find_base_commit_line(file)
        next unless sha_candidate

        sha = @repo.rev_parse(sha_candidate)
        return Detection.new(sha: sha, source: "base_line") if sha && @repo.upstream_commit?(sha)
      end
      nil
    end

    def find_base_commit_line(file)
      File.foreach(file, encoding: "BINARY") do |raw_line|
        line = raw_line.delete_suffix("\n").delete_suffix("\r")
        next unless line.start_with?("base-commit:")
        match = BASE_COMMIT_LINE.match(line)
        return match[1] if match
      end
      nil
    end

    # path => "before" blob hash, first occurrence only: later patches in a
    # series see the result of earlier ones, not the base. A path first seen
    # with an all-zero before-hash is created by the series itself and can
    # never constrain the base, so it stays excluded for the whole series.
    # Skips blob-hash lookup (returns {}) when more than MAX_DISTINCT_PATHS
    # distinct paths are declared.
    def file_info
      @file_info ||= begin
        info = {}
        excluded = Set.new
        distinct_paths = Set.new
        too_many = false

        @patch_files.each do |file|
          break if too_many
          current_path = nil

          File.foreach(file, encoding: "BINARY") do |raw_line|
            line = raw_line.delete_suffix("\n").delete_suffix("\r")

            if line.start_with?("diff --git ")
              current_path = parse_same_diff_git_path(line)
              if current_path
                distinct_paths << current_path
              elsif (any_path = parse_any_diff_git_b_path(line))
                distinct_paths << any_path
              end
              if distinct_paths.size > MAX_DISTINCT_PATHS
                too_many = true
                break
              end
            elsif current_path && line.start_with?("index ")
              if (match = INDEX_LINE.match(line))
                before = match[1]
                unless info.key?(current_path) || excluded.include?(current_path)
                  if before.match?(/\A0+\z/)
                    excluded << current_path
                  else
                    info[current_path] = before
                  end
                end
              end
              current_path = nil
            elsif current_path && (line.start_with?("@@ ", "--- ", "+++ "))
              current_path = nil
            end
          end
        end

        too_many ? {} : info
      end
    end

    # Exact O(L) parser for "diff --git a/<p> b/<p>" without regex backtracking.
    def parse_same_diff_git_path(line)
      rest = line.byteslice(11..-1)
      return nil unless rest && rest.bytesize >= 7 && rest.start_with?("a/")
      return nil unless (rest.bytesize - 5).even?

      path_len = (rest.bytesize - 5) / 2
      return nil unless rest.byteslice(2 + path_len, 3) == " b/"

      a_path = rest.byteslice(2, path_len)
      b_path = rest.byteslice(5 + path_len, path_len)
      a_path == b_path ? a_path : nil
    end

    def parse_any_diff_git_b_path(line)
      idx = line.rindex(" b/")
      return nil unless idx && idx > 11
      path = line.byteslice((idx + 3)..-1)
      path.empty? ? nil : path
    end

    def from_blob_hashes
      return nil if file_info.empty?

      outer_deadline = GitRepo.current_deadline

      GitRepo.with_deadline(HISTORY_DEADLINE) do
        master = @repo.rev_parse("master")
        return nil unless master

        return Detection.new(sha: master, source: "master_head") if matches?(master)

        args = [ "log", "master", "--pretty=format:%H", "-n", HISTORY_LIMIT.to_s ]
        args += [ "--until", @submission_date.iso8601 ] if @submission_date
        log_result = @repo.run(*args, "--", *file_info.keys)
        raise GitRepo::TimeoutError, log_result.output if log_result.timed_out?
        return nil unless log_result.success?

        log_result.stdout.each_line do |raw_commit|
          commit = raw_commit.strip
          next if commit.empty?
          if GitRepo.budget_exhausted?
            raise GitRepo::TimeoutError, "message budget exhausted" if outer_exhausted?(outer_deadline)
            return nil
          end
          return Detection.new(sha: commit, source: "history") if matches?(commit)
        end

        nil
      end
    rescue GitRepo::TimeoutError
      raise if outer_exhausted?(outer_deadline)
      nil
    end

    def outer_exhausted?(outer_deadline)
      !outer_deadline.nil? && GitRepo.monotonic_now >= outer_deadline
    end

    def from_submission_date
      return nil unless @submission_date

      result = @repo.run("rev-list", "-1", "--before", @submission_date.iso8601, "master")
      raise GitRepo::TimeoutError, result.output if result.timed_out?
      sha = result.stdout.strip
      return nil unless result.success? && sha.match?(/\A[0-9a-f]{40}\z/)

      Detection.new(sha: sha, source: "submission_head")
    end

    def matches?(commit)
      blobs = @repo.blob_shas(commit, file_info.keys)
      file_info.all? do |path, before|
        blob = blobs[path]
        blob && (blob == before || blob.start_with?(before) || before.start_with?(blob))
      end
    end
  end
end
