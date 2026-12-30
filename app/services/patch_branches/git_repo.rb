require "fileutils"

module PatchBranches
  class GitRepo
    Error = Class.new(StandardError)
    TimeoutError = Class.new(Error)

    LOCAL_TIMEOUT = 60
    NETWORK_TIMEOUT = 120
    UPSTREAM_FETCH_TIMEOUT = 300
    TERM_GRACE = 2.0
    DRAIN_GRACE = 2.0
    AUTO_GC_OFF = %w[-c maintenance.auto=false -c gc.auto=0 -c gc.autoDetach=false].freeze

    DEADLINE_KEY = :patch_branches_git_repo_deadline
    PREP_DEADLINE_KEY = :patch_branches_git_repo_prep_deadline

    Result = Struct.new(:stdout, :stderr, :exitstatus, :timed_out, :termsig) do
      def success?
        !timed_out && termsig.nil? && exitstatus == 0
      end

      def timed_out?
        !!timed_out
      end

      def signaled?
        !termsig.nil?
      end

      def killed?
        timed_out? || signaled?
      end

      def output
        [ stdout, stderr ].reject { |s| s.to_s.empty? }.join("\n")
      end
    end

    def self.monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def self.current_deadline
      Thread.current[DEADLINE_KEY]
    end

    def self.remaining_budget
      d = current_deadline
      d ? d - monotonic_now : nil
    end

    def self.budget_exhausted?
      r = remaining_budget
      !r.nil? && r <= 0
    end

    def self.with_deadline(seconds)
      with_deadline_at(monotonic_now + seconds) { yield }
    end

    def self.with_deadline_at(deadline)
      previous = Thread.current[DEADLINE_KEY]
      Thread.current[DEADLINE_KEY] = [ previous, deadline ].compact.min
      yield
    ensure
      Thread.current[DEADLINE_KEY] = previous
    end

    def self.with_independent_budget(seconds)
      previous = Thread.current[DEADLINE_KEY]
      Thread.current[DEADLINE_KEY] = monotonic_now + seconds
      yield
    ensure
      Thread.current[DEADLINE_KEY] = previous
    end

    def self.current_prep_deadline
      Thread.current[PREP_DEADLINE_KEY]
    end

    def self.with_prep_deadline(seconds)
      previous = Thread.current[PREP_DEADLINE_KEY]
      target = monotonic_now + seconds
      Thread.current[PREP_DEADLINE_KEY] = [ previous, target ].compact.min
      yield
    ensure
      Thread.current[PREP_DEADLINE_KEY] = previous
    end

    attr_reader :dir

    def initialize(dir, on_kill: nil)
      @dir = dir.to_s
      @on_kill = on_kill
    end

    # scrub: git output can contain invalid UTF-8 (patch content in errors),
    # callers run regexes over it. raw: skips it for callers that parse byte
    # offsets out of the output, where a scrub substitution would shift them;
    # the output is tagged binary there so the byte contract enforces itself.
    def run(*args, env: {}, stdin: nil, stdin_file: nil, raw: false, timeout: LOCAL_TIMEOUT, rlimits: nil)
      effective_timeout = compute_timeout(timeout)
      if effective_timeout && effective_timeout <= 0
        msg = "git #{args.first} timed out (budget exhausted)"
        return Result.new(raw ? "".b : "", raw ? msg.b : msg, nil, true, nil)
      end

      stdout, stderr, status, timed_out = spawn_and_capture(
        args, env: env, stdin: stdin, stdin_file: stdin_file,
        timeout: effective_timeout, rlimits: rlimits
      )

      if timed_out
        note = "git #{args.first} timed out after #{effective_timeout.round(1)}s"
        stderr = stderr.empty? ? note.b : "#{stderr}\n#{note}".b
      end

      if raw
        stdout.force_encoding(Encoding::BINARY)
        stderr.force_encoding(Encoding::BINARY)
      else
        stdout = stdout.force_encoding(Encoding::UTF_8).scrub
        stderr = stderr.force_encoding(Encoding::UTF_8).scrub
      end

      result = Result.new(stdout, stderr, timed_out ? nil : status&.exitstatus, timed_out, status&.termsig)
      @on_kill&.call(self, result) if result.killed?
      result
    end

    def run!(*args, **opts)
      result = run(*args, **opts)
      raise TimeoutError, "git #{args.join(' ')} timed out: #{result.output}" if result.timed_out?
      raise Error, "git #{args.join(' ')} failed: #{result.output}" unless result.success?
      result
    end

    def rev_parse(ref)
      result = run("rev-parse", "--verify", "--quiet", "#{ref}^{commit}")
      raise TimeoutError, result.output if result.timed_out?
      result.success? ? result.stdout.strip : nil
    end

    def blob_sha(commit, path)
      result = run("rev-parse", "--verify", "--quiet", "#{commit}:#{path}")
      raise TimeoutError, result.output if result.timed_out?
      result.success? ? result.stdout.strip : nil
    end

    # path => blob sha for all requested paths present at commit, one git
    # spawn total; missing paths are simply absent from the hash
    def blob_shas(commit, paths)
      result = run("ls-tree", "-z", commit, "--", *paths)
      raise TimeoutError, result.output if result.timed_out?
      return {} unless result.success?

      result.stdout.split("\0").each_with_object({}) do |entry, blobs|
        meta, path = entry.split("\t", 2)
        next unless meta && path
        _mode, type, sha = meta.split(" ", 3)
        blobs[path] = sha if type == "blob"
      end
    end

    # reachable from master, an upstream branch or a tag; anything else
    # (rejected patch branches, fetched CI refs) is local and untrusted
    def upstream_commit?(sha, remote: "postgres")
      return false unless sha.to_s.match?(/\A[0-9a-f]{40}\z/)
      anc = run("merge-base", "--is-ancestor", sha, "refs/heads/master")
      raise TimeoutError, anc.output if anc.timed_out?
      return true if anc.success?

      result = run("for-each-ref", "--count=1", "--contains", sha, "--format=%(refname)",
                   "refs/remotes/#{remote}/", "refs/tags/")
      raise TimeoutError, result.output if result.timed_out?
      result.success? && result.stdout.strip.present?
    end

    # committer time of a commit, nil when the sha is unknown
    def commit_time(sha)
      result = run("show", "-s", "--format=%cI", "#{sha}^{commit}")
      raise TimeoutError, result.output if result.timed_out?
      return nil unless result.success?
      Time.zone.parse(result.stdout.strip)
    rescue ArgumentError
      nil
    end

    # ancestry count from root; for master ancestors (the common case, master
    # is linear) height differences are commit distances. A non-master base
    # (rare base_line rows landing on a REL_*_STABLE tag) yields an inflated
    # height that understates staleness - display-only, accepted.
    def commit_height(sha)
      result = run("rev-list", "--count", "#{sha}^{commit}")
      raise TimeoutError, result.output if result.timed_out?
      result.success? ? result.stdout.strip.to_i : nil
    end

    # File.exist? alone is not enough: a missing .git makes git walk up to
    # the parent repo, so rev_parse alone is not enough either (it would
    # resolve HEAD there instead of failing). Need both.
    def healthy_worktree?
      File.exist?(File.join(@dir, ".git")) && !!rev_parse("HEAD")
    end

    # (re)create the worktree at path if it is missing or broken; a
    # worktree killed mid-setup can look present but broken forever otherwise
    def ensure_worktree!(path, branch: "master", force_recreate: false)
      return if !force_recreate && GitRepo.new(path, on_kill: @on_kill).healthy_worktree?

      FileUtils.mkdir_p(File.dirname(path))
      run("worktree", "remove", "--force", path)
      FileUtils.rm_rf(path)
      run("worktree", "prune")
      run!("worktree", "add", "--quiet", "--detach", path, branch)
    end

    private

    def compute_timeout(timeout)
      rem = self.class.remaining_budget
      [ timeout, rem ].compact.min
    end

    def spawn_and_capture(args, env:, stdin:, stdin_file:, timeout:, rlimits:)
      out_r, out_w = IO.pipe
      err_r, err_w = IO.pipe
      out_r.binmode
      err_r.binmode

      in_r = in_w = file_in = nil
      spawn_opts = { chdir: @dir, pgroup: true, out: out_w, err: err_w }
      if stdin_file
        file_in = File.open(stdin_file, "rb")
        spawn_opts[:in] = file_in
      elsif stdin
        in_r, in_w = IO.pipe
        in_w.binmode
        spawn_opts[:in] = in_r
      else
        spawn_opts[:in] = File::NULL
      end
      spawn_opts.merge!(rlimits) if rlimits

      pid = Process.spawn(env, "git", *AUTO_GC_OFF, *args, **spawn_opts)
      out_w.close
      err_w.close
      in_r&.close
      file_in&.close

      stdout = +"".b
      stderr = +"".b
      stdin_bytes = stdin ? stdin.b : nil
      stdin_offset = 0
      if in_w && stdin_bytes.empty?
        in_w.close
        in_w = nil
      end

      readers = [ out_r, err_r ]
      deadline = self.class.monotonic_now + timeout
      drain_deadline = nil
      status = nil
      timed_out = false

      loop do
        if status.nil?
          reaped = Process.waitpid2(pid, Process::WNOHANG)
          if reaped
            status = reaped.last
            if in_w
              in_w.close unless in_w.closed?
              in_w = nil
            end
            drain_deadline = [ deadline, self.class.monotonic_now + DRAIN_GRACE ].min
          end
        end

        break if status && readers.empty?

        active_deadline = status ? drain_deadline : deadline
        rem = active_deadline - self.class.monotonic_now
        if rem <= 0
          timed_out = true
          break
        end

        writers = in_w ? [ in_w ] : nil
        wait_for = if status
                     rem
        elsif readers.empty? && writers.nil?
                     [ rem, 0.002 ].min
        else
                     [ rem, 0.05 ].min
        end
        ready_r, ready_w, = IO.select(readers, writers, nil, wait_for)

        if ready_w && in_w
          begin
            written = in_w.write_nonblock(stdin_bytes.byteslice(stdin_offset, 65_536))
            stdin_offset += written
            if stdin_offset >= stdin_bytes.bytesize
              in_w.close
              in_w = nil
            end
          rescue IO::WaitWritable
            # try next tick
          rescue Errno::EPIPE, IOError
            in_w.close unless in_w.closed?
            in_w = nil
          end
        end

        ready_r&.each do |io|
          loop do
            chunk = io.read_nonblock(65_536, exception: false)
            case chunk
            when :wait_readable
              break
            when nil
              readers.delete(io)
              break
            else
              (io == out_r ? stdout : stderr) << chunk
            end
          rescue IOError
            readers.delete(io)
            break
          end
        end
      end

      if timed_out
        status = terminate_process_group(pid, status)
      end

      [ stdout, stderr, status, timed_out ]
    ensure
      [ out_r, out_w, err_r, err_w, in_r, in_w, file_in ].each do |io|
        io.close if io && !io.closed?
      rescue IOError
        nil
      end
    end

    def terminate_process_group(pid, status)
      begin
        Process.kill("TERM", -pid)
      rescue Errno::ESRCH
        nil
      end

      grace_deadline = self.class.monotonic_now + TERM_GRACE
      while self.class.monotonic_now < grace_deadline
        if status.nil?
          reaped = Process.waitpid2(pid, Process::WNOHANG)
          status = reaped.last if reaped
        end
        break if status && !group_alive?(pid)
        sleep 0.02
      end

      begin
        Process.kill("KILL", -pid)
      rescue Errno::ESRCH
        nil
      end

      if status.nil?
        _, status = Process.waitpid2(pid)
      end
      status
    end

    def group_alive?(pid)
      Process.kill(0, -pid)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end
  end
end
