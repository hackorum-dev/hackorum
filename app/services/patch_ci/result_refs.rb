module PatchCi
  # Fetches and reads result payloads out of refs/hackorum-ci/*.
  # Supports targeted fetching with backoff/5-strike timeout settling and
  # checks object type/size via cat-file --batch-check before reading blobs.
  class ResultRefs
    # abnormal batch output must never look like "no payload": a partial map
    # records infra_error for runs that reported fine
    ReadError = Class.new(StandardError)

    TerminalError = Struct.new(:message, keyword_init: true)
    FetchResult = Struct.new(:ok, :skipped_ids, :absent_ids, :terminal_errors, :selected_refs, :error,
                             keyword_init: true) do
      def success?
        !!ok
      end
    end

    NAMESPACE = "refs/hackorum-ci".freeze
    REFSPEC = "+#{NAMESPACE}/*:#{NAMESPACE}/*".freeze
    CHUNK = 100

    LS_REMOTE_TIMEOUT = PatchBranches::GitRepo::NETWORK_TIMEOUT
    BATCH_FETCH_TIMEOUT = PatchBranches::GitRepo::NETWORK_TIMEOUT
    FALLBACK_BUDGET = 120
    INDIVIDUAL_FETCH_TIMEOUT = 30
    BACKOFF_PAUSES = [ 5.minutes, 15.minutes, 45.minutes, 2.hours ].freeze
    TIMEOUT_STRIKES_LIMIT = 5

    BATCH_CHECK_OBJ = /\A([0-9a-f]{40,64}) ([a-z]+)(?: (\d+))?\z/
    INVALID_BRANCH_REF = /[\x00-\x20\x7f~^:?*\[\\]|\.\.|@\{|\/\/|\A\/|\/\z|(?:\A|\/)\.|(?:\.lock|\.)(?:\z|\/)/

    def self.positive_run_id(id)
      case id
      when Integer
        id.positive? ? id : nil
      when String
        /\A[1-9]\d*\z/.match?(id) ? id.to_i : nil
      end
    end

    def self.run_id_for(ref)
      positive_run_id(ref.to_s.split("/").last) || 0
    end

    def self.valid_branch?(branch)
      b = branch.to_s
      !b.empty? && !INVALID_BRANCH_REF.match?(b)
    end

    def self.ref_for(branch, run_id)
      "#{NAMESPACE}/#{branch}/#{run_id}"
    end

    def self.valid_ref_for?(ref, run_id)
      id = positive_run_id(run_id)
      return false unless id && ref.is_a?(String)
      return false unless ref.start_with?("#{NAMESPACE}/")

      suffix = ref.delete_prefix("#{NAMESPACE}/")
      slash = suffix.rindex("/")
      return false unless slash

      branch = suffix[0...slash]
      tail = suffix[(slash + 1)..]
      valid_branch?(branch) && positive_run_id(tail) == id
    end

    def initialize(repo, remote: "origin", now: -> { Time.current })
      @repo = repo
      @remote = remote
      @now = now
      @backoff = {}
    end

    # Wildcard fetch for full/backfill callers.
    def fetch!
      @repo.run("fetch", "--quiet", "--prune", @remote, REFSPEC,
                timeout: BATCH_FETCH_TIMEOUT)
    end

    # Targeted fetch for unrecorded completed non-cancelled runs.
    # Accepts Run objects (with #id and #branch) or a { run_id => branch } hash.
    # Missing, blank, or invalid branches count as absent (no wildcard lookup).
    # Uses ls-remote for exact refs/hackorum-ci/<branch>/<run_id>, prunes stale
    # local refs, skips locally up-to-date refs, batches multiple refs with
    # individual fallback (120s budget, 30s per-ref minimum), backs off from the
    # time of each failure, and settles on the 5th full 30s timeout for the same
    # (run_id, remote_sha). Returns selected_refs ({ run_id => full_ref }) for
    # bound payload reads.
    def fetch_for!(targets)
      wanted = normalize_targets(targets)
      if wanted.empty?
        return FetchResult.new(ok: true, skipped_ids: Set.new, absent_ids: Set.new,
                               terminal_errors: {}, selected_refs: {})
      end

      local_refs = list_local_refs
      return local_refs if local_refs.is_a?(FetchResult)

      remote_refs = list_remote_refs(wanted)
      return remote_refs if remote_refs.is_a?(FetchResult)

      now = @now.call
      skipped_ids = Set.new
      absent_ids = Set.new
      terminal_errors = {}
      selected_refs = {}
      to_fetch = []
      stale_local_refs = []

      wanted.each do |id, branch|
        if branch == :invalid
          @backoff.delete(id)
          absent_ids << id
          next
        end

        remote_info = remote_refs[id]
        local_for_id = local_refs[id]

        if remote_info.nil?
          @backoff.delete(id)
          absent_ids << id
          stale_local_refs.concat(local_for_id.keys) if local_for_id.any?
          next
        end

        remote_ref = remote_info[:ref]
        remote_sha = remote_info[:sha]

        local_for_id.each_key do |local_ref|
          stale_local_refs << local_ref if local_ref != remote_ref
        end

        if local_for_id[remote_ref] == remote_sha
          @backoff.delete(id)
          selected_refs[id] = remote_ref
          next
        end

        entry = @backoff[id]
        if entry && (entry[:sha] != remote_sha || entry[:ref] != remote_ref)
          @backoff.delete(id)
          entry = nil
        end

        if entry && now < entry[:next_retry_at]
          skipped_ids << id
          next
        end

        to_fetch << id
      end

      prune_stale_local_refs(stale_local_refs.uniq) if stale_local_refs.any?

      if to_fetch.size == 1
        id = to_fetch.first
        info = remote_refs[id]
        res = fetch_refspecs([ refspec_for(info[:ref]) ], timeout: INDIVIDUAL_FETCH_TIMEOUT)
        handle_individual_result(id, info, res,
                                 skipped_ids: skipped_ids, terminal_errors: terminal_errors,
                                 selected_refs: selected_refs)
      elsif to_fetch.size > 1
        refspecs = to_fetch.map { |id| refspec_for(remote_refs[id][:ref]) }
        batch_res = fetch_refspecs(refspecs, timeout: BATCH_FETCH_TIMEOUT)
        if batch_res.success?
          to_fetch.each do |id|
            @backoff.delete(id)
            selected_refs[id] = remote_refs[id][:ref]
          end
        else
          fallback_fetch(to_fetch, remote_refs,
                         skipped_ids: skipped_ids, terminal_errors: terminal_errors,
                         selected_refs: selected_refs)
        end
      end

      FetchResult.new(ok: true, skipped_ids: skipped_ids, absent_ids: absent_ids,
                      terminal_errors: terminal_errors, selected_refs: selected_refs)
    end

    # { run_id => raw result.json string or TerminalError }.
    # only: accepts { run_id => full_ref } for targeted bound reads, or run ids
    # / :all for non-targeted reads (which skip ambiguous or non-branch-qualified
    # local refs). Checks type and size with cat-file --batch-check before
    # reading verified blob SHAs via --batch.
    def payloads(only:)
      if only.nil? || !(only == :all || only.is_a?(Hash) || only.is_a?(Enumerable))
        raise ArgumentError, "only: expects run ids, { run_id => ref }, or :all"
      end

      refs = only.is_a?(Hash) ? selected_ref_pairs(only) : listed_ref_pairs(only)
      return {} if refs.empty?

      refs.each_slice(CHUNK).each_with_object({}) do |slice, acc|
        acc.merge!(read_batch(slice))
      end
    end

    private

    def selected_ref_pairs(ref_map)
      seen = Set.new
      ref_map.map do |id, ref|
        run_id = ResultRefs.positive_run_id(id)
        unless run_id && ResultRefs.valid_ref_for?(ref, run_id)
          raise ArgumentError, "invalid result ref mapping: #{id.inspect} => #{ref.inspect}"
        end
        raise ArgumentError, "duplicate run id in result ref mapping: #{run_id}" unless seen.add?(run_id)

        [ ref, run_id ]
      end
    end

    def listed_ref_pairs(only)
      wanted = if only == :all
                 nil
      else
                 ids = only.filter_map { |id| ResultRefs.positive_run_id(id) }.to_set
                 return [] if ids.empty?
                 ids
      end

      listing = @repo.run("for-each-ref", "--format=%(refname)", NAMESPACE)
      # an empty listing from a failed command is indistinguishable from "no
      # refs", which ingests as infra_error for every run in the window
      raise ReadError, "for-each-ref failed: #{message(listing.stderr)}" unless listing.success?

      refs_by_id = Hash.new { |h, k| h[k] = [] }
      listing.stdout.split("\n").each do |ref|
        run_id = ResultRefs.run_id_for(ref)
        next if run_id.zero?
        next if wanted && !wanted.include?(run_id)
        refs_by_id[run_id] << ref
      end

      refs_by_id.filter_map do |run_id, paths|
        next unless paths.size == 1 && ResultRefs.valid_ref_for?(paths.first, run_id)
        [ paths.first, run_id ]
      end
    end

    def normalize_targets(targets)
      result = {}
      if targets.is_a?(Hash)
        targets.each { |id, branch| record_target(result, id, branch) }
      else
        targets.each do |item|
          if item.respond_to?(:id) && item.respond_to?(:branch)
            record_target(result, item.id, item.branch)
          else
            record_target(result, item, nil)
          end
        end
      end
      result
    end

    def record_target(result, id, branch)
      run_id = ResultRefs.positive_run_id(id)
      return if run_id.nil? || result.key?(run_id)

      result[run_id] = ResultRefs.valid_branch?(branch) ? branch.to_s : :invalid
    end

    def refspec_for(ref)
      "+#{ref}:#{ref}"
    end

    def fetch_refspecs(refspecs, timeout:)
      @repo.run("fetch", "--quiet", @remote, *refspecs, timeout: timeout)
    end

    def prune_stale_local_refs(refs)
      deletes = refs.map { |ref| "delete #{ref}\n" }.join
      @repo.run("update-ref", "--stdin", stdin: deletes)
    end

    def list_local_refs
      res = @repo.run("for-each-ref", "--format=%(refname) %(objectname)", NAMESPACE)
      unless res.success?
        return FetchResult.new(ok: false, skipped_ids: Set.new, absent_ids: Set.new,
                               terminal_errors: {}, selected_refs: {},
                               error: "for-each-ref failed: #{message(res.output)}")
      end

      by_id = Hash.new { |h, k| h[k] = {} }
      res.stdout.each_line do |line|
        ref, sha = line.strip.split(" ", 2)
        next unless ref && sha
        run_id = ResultRefs.run_id_for(ref)
        by_id[run_id][ref] = sha unless run_id.zero?
      end
      by_id
    end

    def list_remote_refs(targets)
      queryable = targets.reject { |_id, branch| branch == :invalid }
      return {} if queryable.empty?

      refs = {}
      queryable.each_slice(CHUNK) do |slice|
        expected = {}
        patterns = slice.map do |id, branch|
          ref = ResultRefs.ref_for(branch, id)
          expected[id] = ref
          ref
        end

        res = @repo.run("ls-remote", @remote, *patterns, timeout: LS_REMOTE_TIMEOUT)
        unless res.success?
          return FetchResult.new(ok: false, skipped_ids: Set.new, absent_ids: Set.new,
                                 terminal_errors: {}, selected_refs: {},
                                 error: "ls-remote failed: #{message(res.output)}")
        end

        res.stdout.each_line do |line|
          sha, ref = line.strip.split("\t", 2)
          next unless sha && ref
          next unless ref.start_with?("#{NAMESPACE}/")
          run_id = ResultRefs.run_id_for(ref)
          next if run_id.zero? || expected[run_id] != ref

          refs[run_id] = { ref: ref, sha: sha }
        end
      end
      refs
    end

    def fallback_fetch(run_ids, remote_refs, skipped_ids:, terminal_errors:, selected_refs:)
      deadline = PatchBranches::GitRepo.monotonic_now + FALLBACK_BUDGET
      run_ids.each_with_index do |id, idx|
        remaining = deadline - PatchBranches::GitRepo.monotonic_now
        if remaining < INDIVIDUAL_FETCH_TIMEOUT
          run_ids[idx..].each { |rest_id| skipped_ids << rest_id }
          break
        end

        info = remote_refs[id]
        res = fetch_refspecs([ refspec_for(info[:ref]) ], timeout: INDIVIDUAL_FETCH_TIMEOUT)
        handle_individual_result(id, info, res,
                                 skipped_ids: skipped_ids, terminal_errors: terminal_errors,
                                 selected_refs: selected_refs)
      end
    end

    def handle_individual_result(id, remote_info, result, skipped_ids:, terminal_errors:, selected_refs:)
      if result.success?
        @backoff.delete(id)
        selected_refs[id] = remote_info[:ref]
        return
      end

      remote_sha = remote_info[:sha]
      remote_ref = remote_info[:ref]
      finished_at = @now.call
      entry = @backoff[id] ||= { ref: remote_ref, sha: remote_sha, strikes: 0, failures: 0, next_retry_at: finished_at }
      if result.timed_out?
        entry[:strikes] += 1
        if entry[:strikes] >= TIMEOUT_STRIKES_LIMIT
          @backoff.delete(id)
          terminal_errors[id] = "result ref fetch timed out #{TIMEOUT_STRIKES_LIMIT} times for #{remote_sha[0, 12]}"
          return
        end
        pause = BACKOFF_PAUSES[entry[:strikes] - 1]
        entry[:next_retry_at] = finished_at + pause
      else
        entry[:failures] += 1
        pause = BACKOFF_PAUSES[[ entry[:failures] - 1, BACKOFF_PAUSES.size - 1 ].min]
        entry[:next_retry_at] = finished_at + pause
      end

      skipped_ids << id
    end

    def read_batch(slice)
      requests = slice.map { |ref, _run_id| "#{ref}:result.json" }
      check = @repo.run("cat-file", "--batch-check", stdin: requests.join("\n") + "\n")
      raise ReadError, "cat-file --batch-check failed: #{message(check.stderr)}" unless check.success?

      lines = check.stdout.split("\n", -1)
      lines.pop if lines.last == ""
      raise ReadError, "truncated cat-file --batch-check output" if lines.size < slice.size

      acc = {}
      to_read = []

      slice.each_with_index do |(ref, run_id), idx|
        header = lines[idx]
        req = requests[idx]
        if header == "#{req} missing" || header == "#{req} ambiguous"
          next
        end

        match = BATCH_CHECK_OBJ.match(header)
        raise ReadError, "unexpected cat-file --batch-check line for #{ref}: #{header}" unless match

        sha, type, size_str = match[1], match[2], match[3]
        if type != "blob"
          acc[run_id] = TerminalError.new(message: "result.json is #{type}, expected blob")
        elsif size_str.nil?
          raise ReadError, "missing blob size in cat-file --batch-check line for #{ref}: #{header}"
        elsif size_str.to_i > ResultPayload::MAX_BYTES
          acc[run_id] = TerminalError.new(
            message: "result.json is #{size_str.to_i} bytes (exceeds limit of #{ResultPayload::MAX_BYTES} bytes)"
          )
        else
          to_read << [ ref, run_id, sha ]
        end
      end

      return acc if to_read.empty?

      shas_input = to_read.map { |_, _, sha| sha }.join("\n") + "\n"
      result = @repo.run("cat-file", "--batch", stdin: shas_input, raw: true)
      raise ReadError, "cat-file failed: #{message(result.stderr)}" unless result.success?

      bytes = result.stdout
      pos = 0
      to_read.each do |ref, run_id, _sha|
        eol = bytes.index("\n", pos)
        raise ReadError, "truncated cat-file output before #{ref}" unless eol

        header = bytes[pos...eol]
        pos = eol + 1
        next unless header =~ /\A[0-9a-f]{40,64} [a-z]+ (\d+)\z/

        size = Regexp.last_match(1).to_i
        raise ReadError, "dangling cat-file header for #{ref}" if pos + size > bytes.bytesize

        take = [ size, ResultPayload::MAX_BYTES + 1 ].min
        acc[run_id] = bytes[pos, take].dup.force_encoding(Encoding::UTF_8).scrub
        pos += size + 1
      end

      acc
    end

    def message(stderr)
      stderr.to_s.dup.force_encoding(Encoding::UTF_8).scrub.strip.slice(0, 200)
    end
  end
end
