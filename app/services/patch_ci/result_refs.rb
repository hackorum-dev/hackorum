module PatchCi
  # Fetches and reads result payloads out of refs/hackorum-ci/*.
  # Supports targeted fetching with backoff/5-strike timeout settling and
  # checks object type/size via cat-file --batch-check before reading blobs.
  class ResultRefs
    # abnormal batch output must never look like "no payload": a partial map
    # records infra_error for runs that reported fine
    ReadError = Class.new(StandardError)

    TerminalError = Struct.new(:message, keyword_init: true)
    FetchResult = Struct.new(:ok, :skipped_ids, :absent_ids, :terminal_errors, :error, keyword_init: true) do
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

    def self.run_id_for(ref)
      ref.split("/").last.to_i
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

    # Targeted fetch for specific unrecorded completed non-cancelled run IDs.
    # Uses ls-remote, prunes stale local refs absent on remote, skips locally
    # up-to-date refs, batches multiple refs with individual fallback (120s
    # budget, 30s per-ref minimum), backs off from the time of each failure,
    # and settles on the 5th full 30s timeout for the same (run_id, remote_sha).
    def fetch_for!(run_ids)
      wanted = run_ids.map(&:to_i).reject(&:zero?).uniq
      if wanted.empty?
        return FetchResult.new(ok: true, skipped_ids: Set.new, absent_ids: Set.new, terminal_errors: {})
      end

      local_shas = list_local_shas
      return local_shas if local_shas.is_a?(FetchResult)

      remote_shas = list_remote_shas(wanted)
      return remote_shas if remote_shas.is_a?(FetchResult)

      now = @now.call
      skipped_ids = Set.new
      absent_ids = Set.new
      terminal_errors = {}
      to_fetch = []
      stale_local_refs = []

      wanted.each do |id|
        remote_sha = remote_shas[id]
        if remote_sha.nil?
          @backoff.delete(id)
          absent_ids << id
          stale_local_refs << "#{NAMESPACE}/#{id}" if local_shas.key?(id)
          next
        end

        if local_shas[id] == remote_sha
          @backoff.delete(id)
          next
        end

        entry = @backoff[id]
        if entry && entry[:sha] != remote_sha
          @backoff.delete(id)
          entry = nil
        end

        if entry && now < entry[:next_retry_at]
          skipped_ids << id
          next
        end

        to_fetch << id
      end

      prune_stale_local_refs(stale_local_refs) if stale_local_refs.any?

      if to_fetch.size == 1
        id = to_fetch.first
        res = fetch_refspecs([ refspec_for(id) ], timeout: INDIVIDUAL_FETCH_TIMEOUT)
        handle_individual_result(id, remote_shas[id], res,
                                 skipped_ids: skipped_ids, terminal_errors: terminal_errors)
      elsif to_fetch.size > 1
        batch_res = fetch_refspecs(to_fetch.map { |id| refspec_for(id) }, timeout: BATCH_FETCH_TIMEOUT)
        if batch_res.success?
          to_fetch.each { |id| @backoff.delete(id) }
        else
          fallback_fetch(to_fetch, remote_shas,
                         skipped_ids: skipped_ids, terminal_errors: terminal_errors)
        end
      end

      FetchResult.new(ok: true, skipped_ids: skipped_ids, absent_ids: absent_ids,
                      terminal_errors: terminal_errors)
    end

    # { run_id => raw result.json string or TerminalError }; only: bounds the
    # read to the caller's runs window. Checks type and size with
    # cat-file --batch-check before reading verified blob SHAs via --batch.
    def payloads(only:)
      raise ArgumentError, "only: expects run ids or :all" if only.nil?

      listing = @repo.run("for-each-ref", "--format=%(refname)", NAMESPACE)
      # an empty listing from a failed command is indistinguishable from "no
      # refs", which ingests as infra_error for every run in the window
      raise ReadError, "for-each-ref failed: #{message(listing.stderr)}" unless listing.success?

      wanted = only == :all ? nil : only.to_set
      refs = listing.stdout.split("\n").filter_map do |ref|
        run_id = ResultRefs.run_id_for(ref)
        next if run_id.zero?
        next if wanted && !wanted.include?(run_id)
        [ ref, run_id ]
      end

      refs.each_slice(CHUNK).each_with_object({}) do |slice, acc|
        acc.merge!(read_batch(slice))
      end
    end

    private

    def refspec_for(run_id)
      "+#{NAMESPACE}/#{run_id}:#{NAMESPACE}/#{run_id}"
    end

    def fetch_refspecs(refspecs, timeout:)
      @repo.run("fetch", "--quiet", @remote, *refspecs, timeout: timeout)
    end

    def prune_stale_local_refs(refs)
      deletes = refs.map { |ref| "delete #{ref}\n" }.join
      @repo.run("update-ref", "--stdin", stdin: deletes)
    end

    def list_local_shas
      res = @repo.run("for-each-ref", "--format=%(refname) %(objectname)", NAMESPACE)
      unless res.success?
        return FetchResult.new(ok: false, skipped_ids: Set.new, absent_ids: Set.new,
                               terminal_errors: {},
                               error: "for-each-ref failed: #{message(res.output)}")
      end

      shas = {}
      res.stdout.each_line do |line|
        ref, sha = line.strip.split(" ", 2)
        next unless ref && sha
        run_id = ResultRefs.run_id_for(ref)
        shas[run_id] = sha unless run_id.zero?
      end
      shas
    end

    def list_remote_shas(run_ids)
      shas = {}
      run_ids.each_slice(CHUNK) do |slice|
        ref_names = slice.map { |id| "#{NAMESPACE}/#{id}" }
        res = @repo.run("ls-remote", @remote, *ref_names, timeout: LS_REMOTE_TIMEOUT)
        unless res.success?
          return FetchResult.new(ok: false, skipped_ids: Set.new, absent_ids: Set.new,
                                 terminal_errors: {},
                                 error: "ls-remote failed: #{message(res.output)}")
        end

        res.stdout.each_line do |line|
          sha, ref = line.strip.split("\t", 2)
          next unless sha && ref
          run_id = ResultRefs.run_id_for(ref)
          shas[run_id] = sha unless run_id.zero?
        end
      end
      shas
    end

    def fallback_fetch(run_ids, remote_shas, skipped_ids:, terminal_errors:)
      deadline = PatchBranches::GitRepo.monotonic_now + FALLBACK_BUDGET
      run_ids.each_with_index do |id, idx|
        remaining = deadline - PatchBranches::GitRepo.monotonic_now
        if remaining < INDIVIDUAL_FETCH_TIMEOUT
          run_ids[idx..].each { |rest_id| skipped_ids << rest_id }
          break
        end

        res = fetch_refspecs([ refspec_for(id) ], timeout: INDIVIDUAL_FETCH_TIMEOUT)
        handle_individual_result(id, remote_shas[id], res,
                                 skipped_ids: skipped_ids, terminal_errors: terminal_errors)
      end
    end

    def handle_individual_result(id, remote_sha, result, skipped_ids:, terminal_errors:)
      if result.success?
        @backoff.delete(id)
        return
      end

      finished_at = @now.call
      entry = @backoff[id] ||= { sha: remote_sha, strikes: 0, failures: 0, next_retry_at: finished_at }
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
