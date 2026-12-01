require "digest"
require "fileutils"
require "json"
require "set"

module Triage
  module Processor
    class Verifier
      Error = Class.new(StandardError)
      Outcome = Struct.new(:status, :message, :matrix, :mismatches, :unknown, :points, :bisect, keyword_init: true)

      class Stop < StandardError
        attr_reader :outcome

        def initialize(outcome)
          @outcome = outcome
          super(outcome.message.to_s)
        end
      end

      PACK_TIMEOUT = 600
      MAX_BYTES = Triage::Ingestor::MAX_FILE_BYTES
      MAX_CELLS = Triage::Ingestor::MAX_CELLS
      TAIL_BYTES = 64 * 1024
      TAIL_LINES = 20
      MESSAGE_CHARS = 2000
      FEEDBACK_CHARS = 12_000
      VALUE_CHARS = 200
      CONFLICT_CHARS = 400
      TAR = "tar".freeze
      VERSION = /\A[A-Za-z0-9._-]{1,40}\z/
      SHA = /\A[0-9a-f]{8,40}\z/
      FLAVORS = %w[debug release].freeze
      FINDS = %w[fix regression].freeze
      TEST_FILES = %w[test.json test.patch debug.patch].freeze
      VERIFIED_FILES = %w[test.json test.patch debug.patch matrix.json points.json bisect.json].freeze
      PROOF_FILES = %w[points.json bisect.json].freeze
      TEST_TREE = "test/".freeze
      TREE_ENTRIES = 2000
      TREE_BYTES = 50 * 1024 * 1024
      TOO_LARGE = "too large".freeze
      LOG_BYTES = Triage::Ingestor::MAX_LOG_BYTES
      AGENT_PROOFS = "agent-proofs.json".freeze
      JOB_TEST_FILES = { "test.json" => "test/test.json", "test.patch" => "test.patch", "debug.patch" => "debug.patch" }.freeze
      MISMATCH_ADVICE = "A declared outcome that was wrong: correct `expected` in test/test.json to what was measured, " \
                        "or fix the test. The test is then packed and run again. A target that measured broken can not be " \
                        "declared: fix the test for it, or delete its entry from `expected`, or use `not_applicable` only " \
                        "when the test can not apply to that version at all (see the README).\n" \
                        "Then bring `affected_versions` and `summary` in line with the measured table.".freeze
      UNDECLARED_ADVICE = "No target was declared wrongly. You do not need to edit the test. " \
                          "Bring `affected_versions` and `summary` in line with the measured table.".freeze
      REUSED_ADVICE = "This is another thread's test and it stays as it is; your copies are not used. " \
                      "Bring `affected_versions` and `summary` in line with the measured table.".freeze
      INVALID_ADVICE = "Fix this and answer again.".freeze
      FINAL = "Your final answer is again the complete result object.".freeze
      CONFLICTS = "The result disagrees with the measured table:".freeze
      UNCLAIMED = %w[n/a skip broken].freeze

      class SafeDir
        TooLarge = Class.new(StandardError)

        def initialize(dir)
          @dir = File.realpath(dir)
        end

        def stat(rel)
          file = File.join(@dir, rel)
          return nil unless inside?(file)
          st = File.lstat(file)
          st.file? ? st : nil
        rescue SystemCallError
          nil
        end

        def present?(rel)
          File.lstat(File.join(@dir, rel))
          true
        rescue SystemCallError
          false
        end

        def read(rel, cap = MAX_BYTES)
          st = stat(rel)
          return nil unless st && st.size <= cap
          File.open(File.join(@dir, rel), File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
            return nil unless f.stat.file?
            f.binmode
            data = f.read(cap + 1) || "".b
            data.bytesize > cap ? nil : data
          end
        rescue SystemCallError, IOError
          nil
        end

        def tail(rel, cap)
          st = stat(rel)
          return nil unless st
          File.open(File.join(@dir, rel), File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
            return nil unless f.stat.file?
            f.binmode
            f.seek([ f.stat.size - cap, 0 ].max)
            f.read(cap) || "".b
          end
        rescue SystemCallError, IOError
          nil
        end

        # one value for the tree under rel, links not followed; file modes are left out
        def tree_digest(rel)
          entries = []
          walk(rel, entries, [ TREE_BYTES ])
          digest = Digest::SHA256.new
          entries.sort_by { |e| e.first.b }.each do |fields|
            fields.each { |f| digest << "#{f.to_s.bytesize}:" << f.to_s.b }
          end
          digest.hexdigest
        rescue TooLarge
          "#{TOO_LARGE} #{entries.size}"
        rescue SystemCallError, IOError
          nil
        end

        def real_dir?(rel)
          dir = File.join(@dir, rel)
          File.lstat(dir).directory? && File.realpath(dir) == dir
        rescue SystemCallError
          false
        end

        def clear(rel)
          file = File.join(@dir, rel)
          return false unless inside?(file)
          FileUtils.rm_rf(file)
          !File.exist?(file) && !File.symlink?(file)
        end

        def write(rel, data)
          return false unless clear(rel)
          File.open(File.join(@dir, rel), File::CREAT | File::EXCL | File::WRONLY | File::NOFOLLOW, 0o644) do |f|
            f.binmode
            f.write(data)
          end
          true
        rescue SystemCallError, IOError
          false
        end

        def fresh_dir(rel)
          return false unless clear(rel)
          Dir.mkdir(File.join(@dir, rel), 0o755)
          true
        rescue SystemCallError
          false
        end

        def test_digests
          JOB_TEST_FILES.transform_values do |rel|
            data = read(rel)
            data && Digest::SHA256.hexdigest(data)
          end
        end

        private

        def walk(rel, entries, budget)
          raise TooLarge if entries.size >= TREE_ENTRIES
          path = File.join(@dir, rel)
          st = File.lstat(path)
          entries << case st.ftype
          when "directory" then [ rel, "d" ]
          when "file" then [ rel, "f", st.size, file_digest(path, budget) ]
          when "link" then [ rel, "l", File.readlink(path) ]
          else [ rel, st.ftype ]
          end
          Dir.children(path).each { |name| walk(File.join(rel, name), entries, budget) } if st.directory?
        end

        def file_digest(path, budget)
          digest = Digest::SHA256.new
          File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
            raise IOError, "not a regular file" unless f.stat.file?
            f.binmode
            while (chunk = f.read(1024 * 1024))
              budget[0] -= chunk.bytesize
              raise TooLarge if budget[0].negative?
              digest << chunk
            end
          end
          digest.hexdigest
        end

        def inside?(file)
          parent = File.dirname(file)
          File.realpath(parent) == parent
        rescue SystemCallError
          false
        end
      end

      def self.verified_dir(paths) = File.join(paths.ctl_dir, "verified")

      # where affected_versions and the verdict contradict the matrix; a version is the target name before the /
      def self.conflicts(result, outcome)
        matrix = outcome&.matrix
        cells = matrix.is_a?(Hash) && matrix["cells"].is_a?(Hash) ? matrix["cells"] : {}
        return [] if cells.empty?

        measured = cells.each_with_object({}) do |(target, cell), by_version|
          (by_version[target.to_s.split("/").first] ||= []) << (cell["outcome"] if cell.is_a?(Hash))
        end
        failing = measured.select { |_, outcomes| outcomes.include?("fail") }.keys
        affected = Array(result.is_a?(Hash) ? result["affected_versions"] : nil).map(&:to_s)
        list = (failing - affected).map { |v| "#{v} fails in the matrix but is not in affected_versions" }
        affected.uniq.each do |v|
          outcomes = measured[v]
          next if outcomes.nil? || outcomes.include?("fail") || outcomes.all? { |o| UNCLAIMED.include?(o) }
          list << "#{v} is in affected_versions but none of its cells fails"
        end
        if result.is_a?(Hash) && result["verdict"] == "already_fixed" && failing.any?
          list << "verdict already_fixed, but #{failing.join(", ")} fails: fixed on some branches only is confirmed_bug"
        end
        list
      end

      def self.feedback(outcome, reused: false, conflicts: [])
        matrix = outcome.matrix.is_a?(Hash) ? outcome.matrix : {}
        cells = matrix["cells"].is_a?(Hash) ? matrix["cells"] : {}
        mismatches = Array(outcome.mismatches).grep(Hash)
        unknown = Array(outcome.unknown)
        undeclared = unknown.to_set
        declared = mismatches.to_h { |m| [ m["target"], m["declared"] ] }

        head = [ "Verification: #{text(outcome.status, 20)}." ]
        tail = []
        problem = %i[invalid failed].include?(outcome.status)
        tail += [ "Problem:", text(outcome.message, MESSAGE_CHARS, lines: true) ] if problem && outcome.message
        tail += proof_lines(outcome) if outcome.matrix
        tail += [ CONFLICTS, *conflicts.map { |c| "- #{text(c, CONFLICT_CHARS)}" } ] if conflicts.any?
        tail += [ advice(problem, reused, mismatches.any?), FINAL ]
        room = FEEDBACK_CHARS - size(head + tail) - 300

        mismatch_lines = mismatches.map do |m|
          "- #{text(m["target"], 100)}: declared #{text(m["declared"], 20)}, measured #{text(m["actual"], 20)}"
        end
        unknown_lines = unknown.map do |t|
          "- #{text(t, 100)}: measured #{text(cells[t].is_a?(Hash) ? cells[t]["outcome"] : nil, 20)}"
        end
        mismatch_lines = fit(mismatch_lines, room / 4)
        unknown_lines = fit(unknown_lines, room / 4)
        cell_lines = fit(cells.map { |t, c| cell_line(t, c, declared, undeclared) }, room - size(mismatch_lines) - size(unknown_lines))

        body = []
        body += [ "Cells (target: declared outcome, measured outcome); matrix.json has the details:", *cell_lines ] if cells.any?
        body += [ "Mismatches, the declared outcome is not the measured one:", *mismatch_lines ] if mismatches.any?
        body += [ "Cells that ran without a declared outcome in test/test.json:", *unknown_lines ] if unknown.any?
        (head + body + tail).join("\n")[0, FEEDBACK_CHARS]
      end

      def self.advice(problem, reused, mismatched)
        return INVALID_ADVICE if problem
        return REUSED_ADVICE if reused

        mismatched ? MISMATCH_ADVICE : UNDECLARED_ADVICE
      end

      def self.cell_line(target, cell, declared, undeclared)
        cell = {} unless cell.is_a?(Hash)
        actual = cell["outcome"]
        said = if declared.key?(target) then declared[target]
        elsif undeclared.include?(target) then "unknown"
        else actual
        end
        line = "- #{text(target, 100)}: declared #{text(said, 20)}, measured #{text(actual, 20)}"
        if cell["signature"]
          "#{line}; signature #{text(compact(cell["signature"]), VALUE_CHARS)}"
        elsif cell["reason"]
          "#{line}; reason #{text(cell["reason"], VALUE_CHARS)}"
        else
          line
        end
      end

      def self.proof_lines(outcome)
        lines = []
        if (p = outcome.points).is_a?(Hash)
          lines << "Proof of the fix (pgt points #{text(p["version"], 40)}/#{text(p["flavor"], 20)}): " \
                   "parent #{text(p["parent"], 40)} #{text(p["parent_outcome"], 20)}, " \
                   "commit #{text(p["commit"], 40)} #{text(p["commit_outcome"], 20)}, #{p["proven"] == true ? "proven" : "not proven"}."
        else
          lines << "Proof of the fix: none (no fix commit to check, or pgt points failed)."
        end
        if (b = outcome.bisect).is_a?(Hash)
          lines << "Introducing commit: the bisect was rerun and found #{text(b["first"], 40)} again; bisect.json kept."
        else
          lines << "Introducing commit: no bisect rerun confirmed it; bisect.json dropped."
        end
        lines
      end

      def self.fit(lines, budget)
        kept = []
        used = 0
        lines.each_with_index do |line, i|
          reserve = i == lines.size - 1 ? 0 : 40
          if used + line.size + 1 + reserve > budget
            kept << "- ... #{lines.size - i} more" if used + 40 <= budget
            break
          end
          kept << line
          used += line.size + 1
        end
        kept
      end

      def self.size(lines) = lines.sum { |l| l.size + 1 }

      def self.compact(value)
        JSON.generate(value)
      rescue JSON::GeneratorError, EncodingError
        value.to_s
      end

      def self.text(value, limit, lines: false)
        return "-" if value.nil?
        out = value.to_s.dup.force_encoding(Encoding::UTF_8).scrub("?")[0, limit]
        out = lines ? out.gsub(/[\x00-\x09\x0b-\x1f\x7f]/, " ") : out.gsub(/[\x00-\x1f\x7f]/, " ")
        out.gsub(/[^\x0a\x20-\x7e]/, "?")
      end

      private_class_method :advice, :cell_line, :proof_lines, :fit, :size, :compact, :text

      def initialize(config:, agy_box:)
        @config = config
        @agy_box = agy_box
      end

      def call(paths, result)
        raise Error, "no control dir #{paths.ctl_dir}" unless File.directory?(paths.ctl_dir)
        raise Error, "no job dir #{paths.job_dir}" unless File.directory?(paths.job_dir)
        @paths = paths
        @job = SafeDir.new(paths.job_dir)
        @result = result.is_a?(Hash) ? result : {}
        @manifest = nil
        @test_tree = nil
        @start_error = nil
        FileUtils.rm_f(paths.verified)
        @verified = self.class.verified_dir(paths)
        FileUtils.rm_rf(@verified)
        Dir.mkdir(@verified, 0o700)
        agent_points, agent_bisect = agent_proofs.values_at(*PROOF_FILES)
        outcome = check(agent_points, agent_bisect)
        @job.clear("points.json") unless outcome.points
        @job.clear("bisect.json") unless outcome.bisect
        write_hashes
        outcome
      end

      def unchanged?(paths)
        stored = JSON.parse(File.read(paths.verified))
        return false unless stored.is_a?(Hash) && VERIFIED_FILES.all? { |name| stored.key?(name) }
        return true if stored["test.patch"].nil?
        SafeDir.new(paths.job_dir).test_digests == stored.slice(*JOB_TEST_FILES.keys)
      rescue SystemCallError, JSON::ParserError
        false
      end

      # a test was verified and neither its files nor the test/ tree it was packed from changed since
      def test_unchanged?(paths)
        stored = JSON.parse(File.read(paths.verified))
        tree = stored.is_a?(Hash) ? stored[TEST_TREE] : nil
        return false unless tree.is_a?(String) && !tree.start_with?(TOO_LARGE) && !stored["test.patch"].nil?
        unchanged?(paths) && SafeDir.new(paths.job_dir).tree_digest("test") == tree
      rescue SystemCallError, JSON::ParserError
        false
      end

      private

      def check(agent_points, agent_bisect)
        test = @result["test"]
        return outcome(:none) if test.nil?
        stop!(:invalid, "test must be null or an object") unless test.is_a?(Hash)
        reused = test["reused_from"]
        if reused.nil?
          pack_own
        elsif reused.is_a?(Integer)
          place_reused(reused)
        else
          stop!(:invalid, "test.reused_from must be null or a topic id")
        end
        outcome = run_matrix(!reused.nil?)
        outcome.points = prove_fix(agent_points)
        outcome.bisect = rerun_bisect(agent_bisect)
        outcome
      rescue Stop => e
        e.outcome
      end

      def outcome(status, message = nil, **rest)
        Outcome.new(status:, message:, matrix: nil, mismatches: [], unknown: [], points: nil, bisect: nil, **rest)
      end

      def stop!(status, message)
        raise Stop, outcome(status, message)
      end

      def accept(name, bytes)
        File.open(File.join(@verified, name), File::CREAT | File::EXCL | File::WRONLY | File::NOFOLLOW, 0o600) do |f|
          f.binmode
          f.write(bytes)
        end
      end

      def write_hashes
        hashes = VERIFIED_FILES.to_h do |name|
          path = File.join(@verified, name)
          [ name, File.file?(path) ? Digest::SHA256.file(path).hexdigest : nil ]
        end
        hashes[TEST_TREE] = @test_tree
        File.write(@paths.verified, JSON.generate(hashes))
      end

      def parse(bytes)
        bytes && JSON.parse(bytes.dup.force_encoding(Encoding::UTF_8).scrub)
      rescue JSON::ParserError
        nil
      end

      # the agent's files win; without them the arguments saved by an earlier call, for a rerun after an abort
      def agent_proofs
        file = File.join(@paths.ctl_dir, AGENT_PROOFS)
        found = PROOF_FILES.select { |name| @job.present?(name) }.to_h { |name| [ name, agent_args(name) ] }
        saved = found.size == PROOF_FILES.size ? {} : saved_proofs(file)
        proofs = PROOF_FILES.to_h { |name| [ name, found.fetch(name) { saved.fetch(name, {}) } ] }
        File.write(file, JSON.generate(proofs)) if found.any?
        proofs
      end

      def saved_proofs(file)
        data = JSON.parse(File.read(file))
        data.is_a?(Hash) ? PROOF_FILES.to_h { |name| [ name, proof_args(data[name]) ] } : {}
      rescue SystemCallError, JSON::ParserError
        {}
      end

      def agent_args(name)
        data = parse(@job.read(name))
        @job.clear(name)
        proof_args(data)
      end

      def proof_args(data)
        return {} unless data.is_a?(Hash)
        {
          "version" => version_arg(data["version"]), "flavor" => (data["flavor"] if FLAVORS.include?(data["flavor"])),
          "find" => (data["find"] if FINDS.include?(data["find"])), "commit" => sha_arg(data["commit"]),
          "old" => sha_arg(data["old"]), "new" => sha_arg(data["new"]), "first" => sha_arg(data["first"])
        }.compact
      end

      def version_arg(value)
        value if value.is_a?(String) && value.match?(VERSION) && !value.start_with?("-")
      end

      def sha_arg(value)
        return nil unless value.is_a?(String)
        sha = value.downcase
        sha if sha.match?(SHA)
      end

      def same_commit?(a, b)
        a = sha_arg(a)
        b = sha_arg(b)
        !!(a && b && (a.start_with?(b) || b.start_with?(a)))
      end

      def capped(rel)
        st = @job.stat(rel)
        return nil unless st
        stop!(:invalid, "#{rel} is over #{MAX_BYTES} bytes, make it smaller") if st.size > MAX_BYTES
        @job.read(rel) || stop!(:invalid, "#{rel} can not be read")
      end

      def needs_debug_patch?(manifest)
        manifest.is_a?(Hash) && manifest["needs"].is_a?(Hash) && manifest["needs"]["debug_patch"] == true
      end

      def pack_own
        stop!(:invalid, "test/ must be a directory in the job dir, not a symlink") unless @job.real_dir?("test")
        manifest = capped("test/test.json") || stop!(:invalid, "test/test.json is missing or not a regular file")
        unless @job.stat("debug.patch")
          stop!(:invalid, "the manifest needs debug.patch, a regular file in the job dir") if needs_debug_patch?(parse(manifest))
          stop!(:invalid, "debug.patch is not a regular file") if @job.present?("debug.patch")
        end
        debug = capped("debug.patch")
        stop!(:invalid, "test.patch can not be removed") unless @job.clear("test.patch")
        patch = packed
        @test_tree = @job.tree_digest("test")
        accept("test.json", manifest)
        accept("test.patch", patch)
        accept("debug.patch", debug) if debug
        @manifest = parse(manifest)
      end

      def packed
        run = mechanical("pack", %w[pgt pack], PACK_TIMEOUT)
        failure(:failed, "pgt pack #{describe(run)}", "pack") if run.nil? || run.aborted
        unless run.exit_code == 0 && !run.timed_out && @job.stat("test.patch")
          @job.clear("test.patch")
          why = run.exit_code == 0 && !run.timed_out ? "wrote no regular test.patch" : describe(run)
          failure(:invalid, "pgt pack #{why}", "pack")
        end
        capped("test.patch")
      rescue Stop
        @job.clear("test.patch")
        raise
      end

      def place_reused(id)
        stop!(:failed, "no bundle at #{@paths.bundle}") unless File.file?(@paths.bundle)
        stored = stored_test(id)
        stop!(:invalid, "the bundle has no stored test for topic #{id}") unless stored["test.json"] && stored["test.patch"]
        placed = @job.fresh_dir("test") && @job.write("test/test.json", stored["test.json"]) &&
                 @job.write("test.patch", stored["test.patch"]) &&
                 (stored["debug.patch"] ? @job.write("debug.patch", stored["debug.patch"]) : @job.clear("debug.patch"))
        stop!(:invalid, "the reused test of topic #{id} can not be placed in the job dir") unless placed
        @test_tree = @job.tree_digest("test")
        stored.compact.each { |name, bytes| accept(name, bytes) }
        @manifest = parse(stored["test.json"])
      end

      def stored_test(id)
        dir = File.join(@paths.ctl_dir, "reuse")
        FileUtils.rm_rf(dir)
        Dir.mkdir(dir, 0o700)
        reuse = SafeDir.new(dir)
        TEST_FILES.to_h do |name|
          member = "./candidates/#{id}/#{name}"
          ok = system(TAR, "-xzf", @paths.bundle, "-C", dir, "--no-same-owner", "--no-same-permissions", member,
                      in: File::NULL, out: File::NULL, err: File::NULL)
          stop!(:failed, "#{TAR} could not be run") if ok.nil?
          rel = "candidates/#{id}/#{name}"
          st = reuse.stat(rel)
          stop!(:invalid, "the stored #{name} of topic #{id} is over #{MAX_BYTES} bytes") if ok && st && st.size > MAX_BYTES
          [ name, ok ? reuse.read(rel) : nil ]
        end
      end

      def install_targets
        env = JSON.parse(File.read(@paths.verify_env_file))
        installs = env.is_a?(Hash) ? env["installs"] : nil
        targets = installs.is_a?(Array) ? installs.map { |i| i.is_a?(Hash) ? i["target"] : nil } : []
        targets.any? && targets.all?(String) ? targets : nil
      rescue SystemCallError, JSON::ParserError
        nil
      end

      def run_matrix(reused)
        targets = install_targets || stop!(:failed, "#{File.basename(@paths.verify_env_file)} lists no installs")
        stop!(:failed, "matrix.json can not be removed") unless @job.clear("matrix.json")
        run = mechanical("matrix", %w[pgt matrix], @config.matrix_timeout_s)
        failure(:failed, "pgt matrix #{describe(run)}", "matrix") unless finished?(run, [ 0, 3 ])
        st = @job.stat("matrix.json") || failure(:failed, "pgt matrix wrote no regular matrix.json", "matrix")
        stop!(:invalid, "matrix.json is over #{MAX_BYTES} bytes: the test's failure output is too long") if st.size > MAX_BYTES
        bytes = @job.read("matrix.json")
        matrix = parse(bytes)
        failure(:failed, "pgt matrix wrote no usable matrix.json", "matrix") unless matrix.is_a?(Hash) && matrix["cells"].is_a?(Hash)
        cells = matrix["cells"]
        if cells.empty? || cells.size > MAX_CELLS || cells.keys.sort != targets.sort
          stop!(:failed, "matrix.json does not list the installs")
        end
        stop!(:failed, "matrix.json has a cell without an outcome") unless cells.values.all? { |c| c.is_a?(Hash) && c["outcome"].is_a?(String) }
        stop!(:invalid, "the test is declared not applicable on every version") if cells.values.all? { |c| c["outcome"] == "n/a" }
        accept("matrix.json", bytes)
        keep_logs(cells)
        compare(matrix, reused)
      end

      # the cell logs of this run, safe from later runs in the job dir
      def keep_logs(cells)
        dir = File.join(@verified, "logs")
        cells.each_value do |cell|
          name = cell["log"]
          next unless name.is_a?(String) && name.match?(Triage::Ingestor::LOG_NAME)
          next if File.exist?(File.join(@verified, name))
          data = @job.tail(name, LOG_BYTES) or next
          Dir.mkdir(dir, 0o700) unless File.directory?(dir)
          accept(name, data)
        end
      end

      def compare(matrix, reused)
        expected = @manifest.is_a?(Hash) && @manifest["expected"].is_a?(Hash) ? @manifest["expected"] : {}
        mismatches = []
        unknown = []
        matrix["cells"].each do |target, cell|
          actual = cell["outcome"]
          next if actual == "n/a"
          declared = expected[target].nil? ? "unknown" : expected[target]
          if declared == "unknown"
            unknown << target
          elsif declared != actual
            mismatches << { "target" => target, "declared" => declared, "actual" => actual }
          end
        end
        status = if mismatches.any? && !reused then :mismatch
        elsif mismatches.any? || unknown.any? then :unknown
        else :ok
        end
        outcome(status, matrix_message(mismatches, unknown, reused), matrix:, mismatches:, unknown:)
      end

      def matrix_message(mismatches, unknown, reused)
        parts = []
        if mismatches.any?
          head = reused ? "the reused test's stored outcomes differ" : "declared outcomes differ"
          parts << "#{head}: #{mismatches.map { |m| "#{m["target"]} declared #{m["declared"]}, actual #{m["actual"]}" }.join("; ")}"
        end
        parts << "no declared outcome for #{unknown.join(", ")}" if unknown.any?
        parts.any? ? clip(parts.join("; ")) : nil
      end

      def prove_fix(agent)
        fix = @result["fix"]
        return nil unless fix.is_a?(Hash) && fix["status"] == "found" && fix["commits"].is_a?(Array)
        commits = fix["commits"].grep(Hash)
        return nil if commits.empty?
        named = commits.select { |c| same_commit?(c["sha"], agent["commit"]) }
        entry = named.find { |c| c["version"] == agent["version"] } || named.first || commits.first
        version = version_arg(entry["version"])
        sha = sha_arg(entry["sha"])
        flavor = (agent["flavor"] if named.include?(entry)) || "debug"
        return nil unless version && sha && @job.clear("points.json")
        run = mechanical("points", [ "pgt", "points", "--version", version, "--commit", sha, "--flavor", flavor ],
                         @config.points_timeout_s)
        fresh(run, "points.json") do |p|
          same_commit?(p["commit"], sha) && p["version"] == version && p["flavor"] == flavor &&
            p["proven"] == (p["parent_outcome"] == "fail" && p["commit_outcome"] == "pass")
        end
      end

      def rerun_bisect(agent)
        return nil unless @config.verify_bisect
        intro = @result["introduced_by"]
        sha = intro.is_a?(Hash) ? intro["sha"] : nil
        args = agent.values_at("version", "old", "new", "flavor")
        return nil unless agent["find"] == "regression" && args.all? && same_commit?(agent["first"], sha)
        return nil unless @job.clear("bisect.json")
        version, old, new, flavor = args
        run = mechanical("bisect", [ "pgt", "bisect", "--version", version, "--old", old, "--new", new, "--find", "regression",
                                     "--flavor", flavor ], @config.bisect_timeout_s)
        fresh(run, "bisect.json") do |b|
          b["find"] == "regression" && b["version"] == version && b["flavor"] == flavor &&
            same_commit?(b["old"], old) && same_commit?(b["new"], new) && same_commit?(b["first"], sha)
        end
      end

      def fresh(run, name)
        return nil unless finished?(run, [ 0, 1 ])
        bytes = @job.read(name)
        data = parse(bytes)
        return nil unless data.is_a?(Hash) && yield(data)
        accept(name, bytes)
        data
      end

      def finished?(run, codes)
        !!(run && !run.aborted && !run.timed_out && codes.include?(run.exit_code))
      end

      def mechanical(tag, cmd, timeout)
        FileUtils.rm_f(err_file(tag))
        @agy_box.mechanical(job_dir: @paths.job_dir, cmd:, name: "triage-#{@paths.run_id}-v-#{tag}", timeout:,
                            out: File.join(@paths.ctl_dir, "verify-#{tag}.out"), err: err_file(tag),
                            env_file: @paths.verify_env_file)
      rescue SystemCallError, IOError => e
        @start_error = e.message
        nil
      end

      def err_file(tag) = File.join(@paths.ctl_dir, "verify-#{tag}.err")

      def describe(run)
        return "could not start: #{@start_error}" if run.nil?
        return "was aborted" if run.aborted
        return "timed out" if run.timed_out
        "exited with #{run.exit_code.inspect}"
      end

      def failure(status, head, tag)
        stop!(status, clip(head, stderr_tail(tag)))
      end

      def stderr_tail(tag)
        data = File.open(err_file(tag), "rb") do |f|
          f.seek([ f.size - TAIL_BYTES, 0 ].max)
          f.read.to_s
        end
        data.lines.last(TAIL_LINES).join.strip
      rescue SystemCallError, IOError
        ""
      end

      def clip(head, tail = "")
        head = clean(head)[0, MESSAGE_CHARS]
        tail = clean(tail)
        return head if tail.empty?
        room = MESSAGE_CHARS - head.size - 2
        return head if room <= 0
        "#{head}: #{tail.size > room ? tail[-room..] : tail}"
      end

      def clean(text)
        text.to_s.dup.force_encoding(Encoding::UTF_8).scrub.gsub(/[\x00-\x08\x0b-\x1f\x7f]/, "")
      end
    end
  end
end
