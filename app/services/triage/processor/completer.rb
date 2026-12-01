require "fileutils"
require "json"
require "open3"
require "time"
require "date"

module Triage
  module Processor
    class Completer
      Error = Class.new(StandardError)
      Result = Struct.new(:out, :err, :ok, :timed_out)

      GIT_TIMEOUT = 120
      FETCH_BUDGET = 300
      TOKEN_CAP = 2000
      WINDOW_DAYS = 365
      MAX_COMMITS = 30
      MAX_EXAMINED = 100
      MAX_HASHES = 40
      MAX_PATHS = 15
      MAX_MESSAGE_IDS = 20
      MAX_BRANCHES = 10
      MAX_MESSAGE_FILES = 200
      MESSAGE_BYTES = 10 * 1024 * 1024
      JSON_BYTES = 1024 * 1024
      MAX_FILES_TOUCHED = 200
      SUBJECT_CHARS = 200
      HEADS = [ "refs/heads/master", "refs/heads/REL_*_STABLE" ].freeze
      NOISE = /\A(?:Translation updates|Stamp |Update copyright)/
      HASH = /\A[0-9a-f]{7,40}\z/
      HASH_SCAN = /(?<![0-9A-Za-z_])[0-9a-f]{7,40}(?![0-9A-Za-z_])/
      PATH = %r{\A(?:src|contrib)/[A-Za-z0-9_][A-Za-z0-9_./-]*\.(?:c|h|pl|pm|sql|y|l)\z}
      PATH_SCAN = %r{(?:src|contrib)/[A-Za-z0-9_][A-Za-z0-9_./-]*\.(?:c|h|pl|pm|sql|y|l)(?![A-Za-z0-9_])}
      MESSAGE_ID = %r{\A[A-Za-z0-9.!#$%&'*+/=?^_`{|}~@-]{5,200}\z}
      BRANCH = %r{\A[A-Za-z0-9._/-]+\z}
      BUG = /BUG #(\d{3,7})(?!\d)/i
      MESSAGE_FILE = /\A\d+-\d+\.md\z/
      WHY_MENTIONED = "mentioned in thread (may be the cause, not a fix)".freeze
      WHY_REFERENCE = "names a Message-ID or BUG number of the thread".freeze
      BASE_ENV = { "GIT_TERMINAL_PROMPT" => "0", "GIT_CONFIG_NOSYSTEM" => "1", "GIT_CONFIG_GLOBAL" => "/dev/null",
                   "GIT_ASKPASS" => "/bin/false" }.freeze
      LOG_FORMAT = "--format=%x1e%H%x1f%cI%x1f%s%x1f%B".freeze

      def initialize(root:, config:, git_timeout: GIT_TIMEOUT, fetch_budget: FETCH_BUDGET)
        @root = File.expand_path(root)
        @config = config
        @git_timeout = git_timeout
        @fetch_budget = fetch_budget
      end

      def call(paths)
        @paths = paths
        @notes = []
        @candidates_written = false
        @branches_written = false
        @mirror = File.join(@root, "repo.git")
        raise Error, "no mirror at #{@mirror}" unless File.directory?(@mirror)
        installs = load_installs
        @job = File.realpath(paths.job_dir)
        topic = read_json("topic.json")
        messages = read_messages
        step("candidates") { write_candidates(topic, messages) }
        write_notes_only unless @candidates_written
        @notes = []
        links = read_json("links.json")
        step("branches") { write_branches(links) }
        write_branches_file([]) unless @branches_written
        write_env(@paths.env_file, installs, @config.limits)
        write_env(@paths.verify_env_file, installs, @config.verify_limits)
        nil
      rescue SystemCallError, IOError => e
        raise Error, e.message
      end

      private

      def step(name)
        yield
      rescue StandardError => e
        @notes << "#{name} failed: #{one_line(e.message)}"
      end

      def one_line(text, limit = 200)
        text.to_s.scrub.lines.first.to_s.strip[0, limit]
      end

      def load_installs
        path = File.join(@root, "inst", "builds.json")
        data = JSON.parse(File.binread(path))
        installs = data.is_a?(Hash) ? data["installs"] : nil
        raise Error, "builds.json has no installs" unless installs.is_a?(Hash) && installs.any?
        installs.sort_by { |target, _| target }.map do |target, i|
          raise Error, "builds.json: bad entry #{target}" unless i.is_a?(Hash)
          { "target" => target, "version" => i["version"], "sha" => i["sha"], "state" => i["state"] }
        end
      rescue JSON::ParserError, SystemCallError, TypeError, NoMethodError => e
        raise Error, "builds.json: #{e.message}"
      end

      def write_env(file, installs, limits)
        env = { "topic_id" => @paths.topic_id, "run_id" => @paths.run_id, "installs" => installs, "limits" => limits }
        write_file(file, JSON.pretty_generate(env), 0o644)
      end

      def write_file(file, text, mode = 0o644)
        FileUtils.rm_rf(file)
        File.open(file, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, mode) do |f|
          f.chmod(mode)
          f.write(text)
        end
      end

      def regular_under_job?(file)
        return false unless File.lstat(file).file?
        File.realpath(file).start_with?("#{@job}/")
      rescue SystemCallError
        false
      end

      def read_capped(file, cap)
        return nil unless regular_under_job?(file)
        data = File.open(file, File::RDONLY | File::NOFOLLOW) { |f| f.read(cap + 1) }
        return nil if data.nil? || data.bytesize > cap
        data.force_encoding(Encoding::UTF_8).scrub
      rescue SystemCallError
        nil
      end

      def read_json(name)
        text = read_capped(File.join(@job, name), JSON_BYTES)
        if text.nil?
          @notes << "#{name} missing, not a regular file or too large"
          return nil
        end
        JSON.parse(text)
      rescue JSON::ParserError
        @notes << "#{name} is not valid JSON"
        nil
      end

      def read_messages
        dir = File.join(@job, "messages")
        unless File.lstat(dir).directory? && File.realpath(dir) == File.join(@job, "messages")
          @notes << "messages is not a plain directory"
          return []
        end
        names = Dir.children(dir).grep(MESSAGE_FILE).sort
        @notes << "only the first #{MAX_MESSAGE_FILES} of #{names.size} message files read" if names.size > MAX_MESSAGE_FILES
        skipped = 0
        texts = names.first(MAX_MESSAGE_FILES).filter_map do |name|
          read_capped(File.join(dir, name), MESSAGE_BYTES) || (skipped += 1; nil)
        end
        @notes << "#{skipped} message files skipped" if skipped > 0
        texts
      rescue SystemCallError
        @notes << "messages missing"
        []
      end

      def git(*args, limit: nil)
        run_git(args, {}, limit)
      end

      def mirror_git(*args)
        run_git([ "--git-dir=#{@mirror}", "--literal-pathspecs", *args ], {})
      end

      def run_git(args, env, limit = nil)
        limit ||= @git_timeout
        out = err = nil
        Open3.popen3(BASE_ENV.merge(env), "git", *args, pgroup: true) do |stdin, stdout, stderr, thread|
          stdin.close
          readers = [ Thread.new { stdout.read }, Thread.new { stderr.read } ]
          if thread.join(limit)
            out, err = readers.map(&:value)
            return Result.new(clean(out), clean(err), thread.value.success?, false)
          end
          kill(thread.pid)
          thread.join
          readers.each { |r| r.join(1) }
          return Result.new("", "git #{args.first(3).join(' ')[0, 60]} timed out after #{limit}s", false, true)
        end
      rescue SystemCallError => e
        Result.new("", e.message, false, false)
      end

      def kill(pid)
        Process.kill("KILL", -pid)
      rescue SystemCallError
        nil
      end

      def clean(text) = text.to_s.dup.force_encoding(Encoding::UTF_8).scrub

      def message_body(text)
        text.split(/\r?\n\r?\n/, 2)[1].to_s
      end

      def message_id(text)
        header = text.split(/\r?\n\r?\n/, 2).first.to_s
        id = header[/^Message-ID:[ \t]*(.*?)[ \t\r]*$/i, 1].to_s.delete_prefix("<").delete_suffix(">")
        id if id.match?(MESSAGE_ID) && id.count("@") == 1 && !id.start_with?("@") && !id.end_with?("@")
      end

      def since_date(topic)
        date = topic.is_a?(Hash) ? topic["first_at"].to_s[/\A(\d{4}-\d{2}-\d{2})/, 1] : nil
        Date.iso8601(date) && date if date
      rescue Date::Error
        nil
      end

      def write_candidates(topic, messages)
        since = since_date(topic)
        @notes << "no usable report date: path and Message-ID rules skipped" unless since
        bodies = messages.map { |m| message_body(m) }
        thread_paths = collect(bodies, PATH_SCAN, all: MAX_PATHS) { |p| :all if p.match?(PATH) && !p.include?("..") }[:all]
        ids = []
        messages.each do |m|
          break if ids.size >= MAX_MESSAGE_IDS
          id = message_id(m)
          ids << id if id && !ids.include?(id)
        end
        heads = list_heads
        found = {}
        if heads.any?
          mentioned(bodies).each { |sha| add(found, sha, WHY_MENTIONED, 3) }
          if since
            reference_rule(found, heads, since, ids, topic)
            path_rules(found, heads, since, thread_paths)
          end
        else
          @notes << "mirror has no master or REL_*_STABLE heads"
        end
        commits = select_commits(found, since)
        out = { "since" => since, "paths_used" => thread_paths, "commits" => commits }
        out["notes"] = @notes unless @notes.empty?
        write_file(File.join(@job, "candidate_commits.json"), JSON.pretty_generate(out))
        @candidates_written = true
      end

      def write_notes_only
        out = { "since" => nil, "paths_used" => [], "commits" => [], "notes" => @notes }
        write_file(File.join(@job, "candidate_commits.json"), JSON.pretty_generate(out))
      end

      def add(found, sha, why, score, data = nil)
        entry = (found[sha] ||= { why: [], score: 0 })
        entry.merge!(data) if data
        return if entry[:why].include?(why)
        entry[:why] << why
        entry[:score] += score
      end

      def list_heads
        res = mirror_git("for-each-ref", "--format=%(refname)", *HEADS)
        @notes << "heads: #{one_line(res.err)}" unless res.ok
        res.out.lines.map(&:strip).select { |l| l.match?(%r{\Arefs/heads/[A-Za-z0-9_]+\z}) }
      end

      def mentioned(bodies)
        pools = collect(bodies, HASH_SCAN, mixed: MAX_HASHES, rest: MAX_HASHES) do |h|
          h.match?(/\d/) && h.match?(/[a-f]/) ? :mixed : :rest
        end
        hashes = (pools[:mixed] + pools[:rest]).first(MAX_HASHES)
        hashes.filter_map do |h|
          next unless h.match?(HASH)
          res = mirror_git("rev-parse", "--verify", "--quiet", "--end-of-options", "#{h}^{commit}")
          sha = res.out.strip
          sha if res.ok && sha.match?(/\A[0-9a-f]{40}\z/)
        end.uniq
      end

      def collect(bodies, regex, caps)
        pools = caps.keys.to_h { |key| [ key, [] ] }
        seen = 0
        bodies.each do |body|
          body.scan(regex) do
            seen += 1
            break if seen > TOKEN_CAP
            token = Regexp.last_match[0]
            key = block_given? ? yield(token) : :all
            pool = pools[key]
            next if pool.nil? || pool.size >= caps[key] || pool.include?(token)
            pool << token
            break if pools.all? { |k, v| v.size >= caps[k] }
          end
          break if seen > TOKEN_CAP || pools.all? { |k, v| v.size >= caps[k] }
        end
        pools
      end

      def log(heads, since, extra, pathspec = [])
        till = (Date.iso8601(since) + WINDOW_DAYS).iso8601
        res = mirror_git("log", "--no-show-signature", "--since=#{since}T00:00:00Z", "--until=#{till}T00:00:00Z",
                         "--max-count=200", LOG_FORMAT, *extra, *heads, "--", *pathspec)
        @notes << "log: #{one_line(res.err)}" unless res.ok
        res.out.split("\x1e").filter_map do |rec|
          sha, date, subject, body = rec.split("\x1f", 4)
          { sha: sha, date: date, subject: subject, body: body.to_s } if sha.to_s.match?(/\A[0-9a-f]{40}\z/)
        end
      end

      def reference_rule(found, heads, since, ids, topic)
        bug = topic.is_a?(Hash) ? topic["title"].to_s[BUG, 1] : nil
        terms = ids + (bug ? [ "BUG ##{bug}" ] : [])
        return if terms.empty?
        grep = terms.map { |t| "--grep=#{t}" }
        log(heads, since, [ "--fixed-strings", "--regexp-ignore-case", *grep ]).each do |c|
          hit = ids.any? { |id| c[:body].include?(id) } || (bug && c[:body].scan(BUG).flatten.include?(bug))
          add(found, c[:sha], WHY_REFERENCE, 3, c.slice(:date, :subject)) if hit
        end
      end

      def path_rules(found, heads, since, thread_paths)
        thread_paths.each do |path|
          log(heads, since, [], [ path ]).each { |c| add(found, c[:sha], "touches #{path}", 1, c.slice(:date, :subject)) }
        end
      end

      def commit_info(sha)
        res = mirror_git("log", "-1", "--no-show-signature", "--format=%cI%x1f%s", "--end-of-options", sha)
        return nil unless res.ok
        date, subject = res.out.strip.split("\x1f", 2)
        { date: date, subject: subject.to_s }
      end

      # ties go to the commit nearest to the report date
      def select_commits(found, since)
        report = parse_time("#{since}T00:00:00Z") if since
        ranked = found.map { |sha, e| [ sha, e ] }.sort_by do |sha, e|
          e[:date] ||= commit_info(sha)&.fetch(:date, nil)
          [ -e[:score], distance(parse_time(e[:date]), report), sha ]
        end
        kept = []
        ranked.first(MAX_EXAMINED).each do |sha, e|
          break if kept.size >= MAX_COMMITS
          info = e[:subject] ? e : e.merge(commit_info(sha) || {})
          subject = info[:subject].to_s
          next if subject.match?(NOISE)
          branches = containing(sha)
          next if branches.empty?
          next if file_count(sha) > MAX_FILES_TOUCHED
          kept << { "sha" => sha, "date" => info[:date], "subject" => subject[0, SUBJECT_CHARS],
                    "why" => e[:why], "branches" => branches }
        end
        kept
      end

      def parse_time(text)
        Time.iso8601(text.to_s)
      rescue ArgumentError
        nil
      end

      def distance(time, report)
        return Float::INFINITY unless time
        report ? (time - report).abs : time.to_f
      end

      def containing(sha)
        res = mirror_git("for-each-ref", "--contains=#{sha}", "--format=%(refname)", *HEADS)
        res.out.lines.map { |l| l.strip.delete_prefix("refs/heads/") }.reject(&:empty?)
      end

      def file_count(sha)
        res = mirror_git("show", "--format=", "--name-only", "--end-of-options", sha)
        res.ok ? res.out.lines.count { |l| !l.strip.empty? } : 0
      end

      def branch_names(links)
        list = links.is_a?(Hash) ? links["patch_branches"] : nil
        unless list.is_a?(Array)
          @notes << "links.json has no patch_branches list" if links
          return []
        end
        list.first(MAX_BRANCHES)
      end

      def valid_branch?(name)
        name.is_a?(String) && name.size <= 200 && name.match?(BRANCH) && !name.start_with?("-") && !name.include?("..")
      end

      def write_branches(links)
        names = branch_names(links)
        write_branches_file(names.empty? ? [] : fetch_branches(names))
      end

      def write_branches_file(results)
        write_file(File.join(@job, "branches.json"), JSON.pretty_generate("branches" => results, "notes" => @notes))
        @branches_written = true
      end

      def fetch_branches(names)
        repo = File.join(@job, "branches.git")
        prepared = prepare_repo(repo)
        @notes << "branches skipped: #{prepared}" unless prepared == true
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        timed_out = false
        names.map do |name|
          shown = name.to_s.scrub[0, 200]
          next { "name" => shown, "fetched" => false, "error" => "invalid branch name" } unless valid_branch?(name)
          next { "name" => shown, "fetched" => false, "error" => prepared } unless prepared == true
          next { "name" => shown, "fetched" => false, "error" => "skipped after a timeout" } if timed_out
          left = @fetch_budget - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
          next { "name" => shown, "fetched" => false, "error" => "skipped, fetch time budget used up" } if left <= 0
          entry, timed_out = fetch_one(repo, name, [ left, @git_timeout ].min)
          entry
        end
      end

      def prepare_repo(repo)
        FileUtils.rm_rf(repo)
        return "could not clear branches.git" if File.exist?(repo) || File.symlink?(repo)
        res = git("-c", "core.hooksPath=/dev/null", "init", "--bare", "--quiet", "--template=", repo)
        return "init failed: #{one_line(res.err)}" unless res.ok
        info = File.join(repo, "objects", "info")
        FileUtils.mkdir_p(info)
        write_file(File.join(info, "alternates"), "#{File.join(@mirror, 'objects')}\n")
        true
      end

      def fetch_one(repo, name, limit)
        remote = @config.patch_remote
        args = [ "--git-dir=#{repo}", "-c", "core.hooksPath=/dev/null", "-c", "fetch.fsckObjects=true" ]
        args += [ "-c", "protocol.file.allow=always" ] if remote.start_with?("/")
        args += [ "fetch", "--quiet", "--no-tags", "--no-recurse-submodules", "--", remote, "+refs/heads/#{name}:refs/heads/#{name}" ]
        res = git(*args, limit: limit)
        return [ { "name" => name, "fetched" => true, "error" => nil }, false ] if res.ok
        error = one_line(res.err.empty? ? res.out : res.err)
        [ { "name" => name, "fetched" => false, "error" => error.empty? ? "fetch failed" : error }, res.timed_out ]
      end
    end
  end
end
