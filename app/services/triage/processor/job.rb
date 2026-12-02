require "fileutils"
require "json"
require "time"

module Triage
  module Processor
    class Job
      Report = Struct.new(:kind, :fields, :result_path, :files, :reason, keyword_init: true)

      CONTINUE = "Your turn was interrupted and continues now. The container was restarted: servers you started are " \
                 "gone, files in the working directory are kept. Continue where you stopped and finish with the result object.".freeze
      RESEND = "Your previous turn was interrupted before you answered. The container was restarted: servers you " \
               "started are gone, files in the working directory are kept. The message of that turn again:".freeze
      STOPPED_VERIFYING = "stopped during verification".freeze
      AWAITING_UPLOAD = "the report waits for its upload".freeze
      SANDBOX_AGAIN = "%<runner>s denied the agent's actions again and it ran no command".freeze
      DENIED = "%<runner>s refused your last action, and that ended your turn. It refuses every request to run a " \
               "command outside its sandbox and file tools on the paths it guards: do not ask again, find another way.".freeze
      MAX_DENIALS = 3
      RULES_HEAD = "Your result object breaks rules the server checks (\"The answer\" in README.md):".freeze
      SCRATCH = %w[work verify pgdata custom branches.git tmp].freeze
      STOPPING = %w[auth capacity aborted].freeze
      CORRECTABLE = %i[unknown mismatch invalid].freeze
      REUSABLE = %i[ok unknown mismatch invalid].freeze
      COMPARED = %i[ok unknown].freeze
      CTL_GOES = %w[done refused].freeze
      PROOF_FIELDS = %w[test fix introduced_by].freeze
      PROOF_FILES = %w[points.json bisect.json].freeze
      MAX_PARKS = 12
      WAIT_STEP_S = 30
      MIN_TURN_S = 300
      MAX_SCHEMA_ERRORS = 5
      SCHEMA_ERROR_CHARS = 300
      MESSAGE_CHARS = 4000
      SAY_CHARS = 300

      def self.parked_state(paths)
        state = JobState.read(paths)
        state.to_h if state&.resumable?
      end

      # the job keeps its directories; only the run id the server knows it by changes
      def self.adopt!(paths, run_id:)
        state = JobState.read(paths)
        raise ArgumentError, "no parked state at #{paths.state}" unless state&.resumable?

        state["server_run_id"] = run_id
        state.save
        paths
      end

      def initialize(paths:, claim:, config:, runner:, completer:, verifier:, uploads:, home:, quota:, stop:,
                     say: ->(_) { }, sleeper: ->(seconds) { sleep(seconds) }, clock: -> { Time.now.utc },
                     unpacker: Unpacker.new)
        @paths = paths
        @claim = claim
        @config = config
        @runner = runner
        @completer = completer
        @verifier = verifier
        @uploads = uploads
        @home = home
        @quota = quota
        @stop = stop
        @say = say
        @sleeper = sleeper
        @clock = clock
        @unpacker = unpacker
      end

      def run(tar_path)
        @state = JobState.fresh(@paths, @claim)
        guarded { start(tar_path) }
      end

      def resume
        @state = JobState.fresh(@paths, @claim)
        guarded { continue_parked }
      end

      # the server took the report (status done, failed, timeout) or refused it
      def uploaded!(status)
        @state["stage"] = "done"
        @state["parked_reason"] = nil
        save
        remove(@paths.parked)
        return mark_uploaded(status) if @config.keep_jobs

        forget_conversation
        if CTL_GOES.include?(status)
          discard
        else
          discard(ctl: false)
          remove(@paths.bundle)
          remove(Verifier.verified_dir(@paths))
        end
      end

      # the upload was given up: the report goes out with the next claim of the thread
      def park_upload!(reason)
        mark_parked
        @state["parked_reason"] = tidy("upload given up: #{reason}")
        save
      end

      private

      def start(tar_path)
        @paths.create!
        @state["runner"] = @runner.name
        save
        @unpacker.call(@paths, tar_path)
        @completer.call(@paths)
        @home.build_job_home(@paths.home)
        after_turns(agent_turns(:first))
      end

      def continue_parked
        stored = JobState.read(@paths)
        return failure("processor", "no state to resume at #{@paths.state}") unless stored&.resumable?

        @state = stored
        @resumed = true
        @state["server_run_id"] = @claim.run_id
        say("resuming at stage #{@state["stage"]} after turn #{@state["turn"]}")
        # a report stays parked until the server has it
        if @state["stage"] == "upload"
          save
          return saved_report
        end

        switch_runner
        unpark
        prepare_home
        return verify_stage(JSON.parse(File.read(@paths.result))) if @state["stage"] == "verify"

        after_turns(agent_turns(:continue))
      end

      # another runner can not continue the parked one's conversation: it starts its own, on the job's files
      def switch_runner
        was = @state.runner
        @state["runner"] = @runner.name
        return save if was == @runner.name

        say("parked under #{was}, continuing with #{@runner.name}: a new conversation")
        @state["conversation_id"] = nil
        @state["unknown_failures"] = 0
        save
      end

      # the runner's record of the conversation would outlive the job's dirs
      def forget_conversation
        id = @state["conversation_id"]
        return unless id && @state.runner == @runner.name

        @home.forget_conversation(id)
      rescue SystemCallError => e
        say("conversation #{id} not forgotten: #{e.message}")
      end

      def prepare_home
        if File.directory?(@paths.home)
          say("job home token not renewed") unless @home.renew_job_token(@paths.home)
        else
          @home.build_job_home(@paths.home)
        end
      end

      def guarded
        yield
      rescue NoLogin => e
        stopped("auth: #{e.message}")
      rescue Unpacker::Error => e
        failure("processor", e.message)
      rescue StandardError => e
        failure("processor", "#{e.class}: #{e.message}")
      end

      def save
        @state.save
      rescue SystemCallError, IOError => e
        say("state not saved: #{e.message}")
      end

      def after_turns(output) = output.is_a?(Report) ? output : verify_stage(output)

      # kind: :first, :continue (after a wait or a resume), :correction; -> the structured output, or the Report that
      # ends the job
      def agent_turns(kind)
        loop do
          result = turn(kind)
          return accept(result.structured_output) unless result.failure_kind

          report = turn_failed(result)
          return report if report

          kind = :continue
        end
      end

      def turn(kind)
        remove_pid_files if @state["turn"] > 0
        @state["turn"] += 1
        n = @state["turn"]
        timeout = turn_timeout
        save
        say("turn #{n}, timeout #{timeout}s")
        id = @state["conversation_id"]
        message = message_for(kind, timeout) if id
        @state["notice"] = nil
        result = if message
          @runner.resume(@paths, turn: n, timeout:, conversation_id: id, message:)
        else
          @runner.call(@paths, turn: n, timeout:)
        end
        absorb(result)
        say("turn #{n} ended, #{result.commands.to_i} commands, #{result.denied.to_i} actions denied by #{@runner.name}")
        result
      end

      # nil for a first turn, which takes the prompt with its time from the runner
      def message_for(kind, timeout)
        return nil if kind == :first

        notice = "#{@state["notice"]}\n\n" if @state["notice"]
        "#{Turns.where(@paths.job_dir)} #{notice}#{message_text(kind, timeout)}"
      end

      def message_text(kind, timeout)
        minutes = Turns.minutes(timeout)
        pending = @state["pending_message"]
        correction = "This correction turn has #{minutes} minutes.\n#{pending}" if pending
        return correction if kind == :correction
        return "#{RESEND}\n\n#{correction}" if correction

        "#{CONTINUE} You have #{minutes} minutes left in this turn."
      end

      def remove_pid_files
        pgdata = File.join(@paths.job_dir, "pgdata")
        return unless real_dir?(pgdata)

        Dir.children(pgdata).each do |name|
          entry = File.join(pgdata, name)
          next unless real_dir?(entry)

          begin
            File.unlink(File.join(entry, "postmaster.pid"))
          rescue Errno::ENOENT
            nil
          rescue SystemCallError => e
            say("stale pid file in #{entry} not removed: #{e.message}")
          end
        end
      rescue SystemCallError => e
        say("stale pid files not removed: #{e.message}")
      end

      def real_dir?(path)
        File.lstat(path).directory?
      rescue SystemCallError
        false
      end

      def correcting? = @state["retry_turns_used"] > 0

      def turn_timeout
        budget, used = if correcting?
          [ @config.retry_timeout_s, @state["correction_seconds"] ]
        else
          [ @config.turn_timeout_s, @state["agent_seconds"] ]
        end
        [ (budget - used).floor, MIN_TURN_S ].max
      end

      def absorb(result)
        seconds = result.duration_s.to_f
        @state["agent_seconds"] = (@state["agent_seconds"] + seconds).round(1)
        @state["correction_seconds"] = (@state["correction_seconds"] + seconds).round(1) if correcting?
        @state["conversation_id"] = result.conversation_id if result.conversation_id
        @state["commands"] += result.commands.to_i
        add_usage(result.usage)
        @state["unknown_failures"] = silent?(result) ? @state["unknown_failures"] + 1 : 0
        @state["pending_message"] = nil if result.had_model_output || result.failure_kind.nil?
        save
      end

      def add_usage(raw)
        usage = raw.to_h.transform_keys(&:to_s)
        return unless usage.values.any? { |v| v.to_i > 0 }

        before = @state["usage"]
        if !@runner.cumulative_usage? && before.is_a?(Hash)
          usage = before.merge(usage) { |_, was, now| was.to_i + now.to_i }
        end
        @state["usage"] = usage
      end

      def silent?(result) = result.failure_kind == "agent" && !result.had_model_output

      def accept(output)
        File.write(@paths.result, JSON.pretty_generate(output))
        @state["stage"] = "verify"
        save
        output
      end

      # -> a Report, or nil after a wait
      def turn_failed(result)
        kind = result.failure_kind
        # commands ran in this job, so the sandbox works: when a refusal ends the runner's turn, a turn that only had
        # refusals is the agent's doing
        kind = "denied" if kind == "sandbox" && @state["commands"].positive? && @runner.refusal_ends_turn?
        message = result.error_message
        text = "#{kind}: #{message}"
        say("turn #{@state["turn"]} failed, #{text}")
        return denied(message, result) if kind == "denied"
        return failure("refused", message, exit_code: result.exit_code) if kind == "refused"
        return park(text) if kind == "usage_limit"
        return sandbox_stop(text, result) if kind == "sandbox"
        return stopped(text) if STOPPING.include?(kind)
        return failure("timeout", message, exit_code: result.exit_code, timed_out: true) if kind == "timeout"
        return failure("agent", message, exit_code: result.exit_code) unless silent?(result)
        if @state["unknown_failures"] >= 2
          return stopped("#{@runner.name} failed twice without model output: #{message}")
        end

        park(text, wait_s: @config.limit_retry_s)
      end

      # the runner ended the turn at a refused action; the conversation goes on with a note, a few times
      def denied(message, result)
        name = @runner.name
        @state["denials"] += 1
        if @state["denials"] > MAX_DENIALS
          return failure("agent", "#{name} refused the agent's actions #{@state["denials"]} times: #{message}",
                         exit_code: result.exit_code)
        end

        @state["notice"] = "#{format(DENIED, runner: name)} #{name} said: #{message}"
        save
        nil
      end

      # the first one stops the processor; the restart checks the sandbox, so a second one is this conversation's.
      # Without the preflight nothing checked it in between: every one stops.
      def sandbox_stop(text, result)
        if @state["sandbox_stops"] > 0 && @config.sandbox_preflight
          return failure("agent", format(SANDBOX_AGAIN, runner: @runner.name), exit_code: result.exit_code)
        end

        @state["sandbox_stops"] += 1
        save
        stopped(text)
      end

      # -> a Report, or nil once the wait is over
      def park(reason, wait_s: nil)
        mark_parked
        @state["parked_reason"] = tidy(reason)
        save
        return parked(reason) if @config.on_limit == "stop" || @stop.set?
        return parked("usage limit hit #{MAX_PARKS} times") if @state["parks"] >= MAX_PARKS

        verdict, detail = wait_s ? [ :wait, @clock.call + wait_s ] : quota_verdict
        return parked(detail) if verdict == :stop

        at = verdict == :wait ? detail : @clock.call + @config.limit_retry_s
        say("parked, #{reason}, waiting until #{at.getutc.iso8601}")
        return parked(reason) unless wait_until(at)

        @state["parks"] += 1
        unpark
        nil
      end

      def quota_verdict
        @quota.decide(@quota.read, now: @clock.call)
      rescue Quota::Error => e
        say("quota check failed: #{e.message}")
        [ :go ]
      end

      def wait_until(at)
        loop do
          return false if @stop.set?

          left = at - @clock.call
          return true if left <= 0

          @sleeper.call([ left, WAIT_STEP_S ].min)
        end
      end

      def mark_parked
        FileUtils.rm_rf(@paths.parked)
        File.open(@paths.parked, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o644) { }
      rescue SystemCallError => e
        say("parked marker not written: #{e.message}")
      end

      def unpark
        FileUtils.rm_rf(@paths.parked)
        @state["parked_reason"] = nil
        save
      end

      def parked(reason)
        @state["parked_reason"] = tidy(reason)
        save
        report(:parked, reason)
      end

      # a job with a conversation or with the work of an earlier run is kept: a later claim takes it up, without a
      # conversation by a fresh call
      def stopped(reason)
        reason = tidy(reason)
        if @state["conversation_id"] || @resumed
          mark_parked
          @state["parked_reason"] = reason
          save
        else
          discard
        end
        report(:stopped, reason)
      end

      def stopped_verifying
        @state["stage"] = "verify"
        mark_parked
        @state["parked_reason"] = STOPPED_VERIFYING
        save
        report(:stopped, STOPPED_VERIFYING)
      end

      def discard(**which)
        @paths.remove!(**which)
      rescue Paths::Error, SystemCallError => e
        say("job dirs not removed: #{e.message}")
      end

      def report(kind, reason)
        reason = tidy(reason)
        say("#{kind}: #{reason}")
        Report.new(kind:, reason:)
      end

      def verify_stage(result)
        first = nil
        loop do
          return stopped_verifying if @stop.set?

          errors, against = result_errors(result)
          outcome = errors.empty? ? reused(first, result) || check(result) : nil
          return stopped_verifying if @stop.set?

          first ||= [ result, outcome, proof_marks ] if outcome
          conflicts = conflicts(result, outcome)
          message = correction_message(errors, against, outcome, result, conflicts)
          return conclude(result, errors, against, outcome, conflicts) unless message && correction_left?

          result = correction_turn(message)
          return result if result.is_a?(Report)
        end
      end

      # -> [errors, :schema or :rules]; the server's rules only for a result the schema takes
      def result_errors(result)
        schema = JSONSchemer.schema(JSON.parse(File.read(Unpacker.schema_copy(@paths))))
        errors = schema.validate(result).first(MAX_SCHEMA_ERRORS).map { |e| e["error"].to_s[0, SCHEMA_ERROR_CHARS] }
        if errors.any?
          say("result does not match the schema, #{errors.size} errors")
          return [ errors, :schema ]
        end

        errors = Triage::Ingestor.rule_errors(result).first(MAX_SCHEMA_ERRORS)
        say("result breaks the server's rules, #{errors.size} errors") if errors.any?
        [ errors, :rules ]
      end

      def conflicts(result, outcome)
        return [] unless outcome && COMPARED.include?(outcome.status)

        list = Verifier.conflicts(result, outcome)
        say("result disagrees with the measured table, #{list.size} conflicts") if list.any?
        list
      end

      # the first outcome again, when the correction turn changed nothing it depends on
      def reused(first, result)
        return nil unless first

        earlier, outcome, marks = first
        return nil unless REUSABLE.include?(outcome.status)
        return nil unless PROOF_FIELDS.all? { |key| earlier[key] == result[key] } && proof_marks == marks
        return nil unless @verifier.test_unchanged?(@paths)

        say("verification reused: #{outcome.status}")
        outcome
      end

      # what is at the proof file names; the verifier keeps a proven file there, the agent may write a new one
      def proof_marks
        PROOF_FILES.to_h do |name|
          st = File.lstat(File.join(@paths.job_dir, name))
          [ name, [ st.ftype, st.ino, st.size, st.ctime.to_i, st.ctime.nsec ] ]
        rescue Errno::ENOENT
          [ name, nil ]
        end
      end

      def check(result)
        started = @clock.call
        outcome = @verifier.call(@paths, result)
        @state["verify_seconds"] = (@state["verify_seconds"] + (@clock.call - started)).round(1)
        save
        say("verification: #{outcome.status}")
        outcome
      end

      def correction_message(errors, against, outcome, result, conflicts)
        if errors.any?
          head = against == :schema ? "Your result object does not match #{Unpacker::SCHEMA_FILE}:" : RULES_HEAD
          [ head, *errors.map { |e| "- #{e}" }, Verifier::FINAL ].join("\n")
        elsif CORRECTABLE.include?(outcome.status) || conflicts.any?
          test = result["test"]
          Verifier.feedback(outcome, reused: test.is_a?(Hash) && !test["reused_from"].nil?, conflicts:)
        end
      end

      def correction_left?
        @state["retry_turns_used"] < @config.retry_turns && !@state["conversation_id"].nil?
      end

      def correction_turn(message)
        @state["retry_turns_used"] += 1
        @state["correction_seconds"] = 0.0
        @state["pending_message"] = message
        @state["stage"] = "agent"
        save
        say("correction turn #{@state["retry_turns_used"]}")
        agent_turns(:correction)
      end

      def conclude(result, errors, against, outcome, conflicts)
        if errors.any?
          what = against == :schema ? "does not match the schema" : "breaks the server's rules"
          return failure("schema", "result #{what}: #{errors.join("; ")}")
        end
        return failure("verify", verify_message(outcome)) if %i[mismatch invalid].include?(outcome.status)
        return failure("processor", verify_message(outcome)) if outcome.status == :failed
        return failure("verify", conflicts.join("; ")) if conflicts.any?

        files = @uploads.collect(@paths, result, outcome, last_turn: @state["turn"])
        if outcome.status != :none && !@verifier.unchanged?(@paths)
          return failure("verify", "test files changed after verification")
        end

        upload(report_fields, result_path: @paths.result, files:)
      end

      def verify_message(outcome)
        return outcome.message if outcome.message.present?

        targets = Array(outcome.mismatches).grep(Hash).map { |m| m["target"] }
        [ "verification #{outcome.status}", targets.join(", ").presence ].compact.join(": ")
      end

      def failure(kind, message, exit_code: nil, timed_out: false)
        code = exit_code.is_a?(Integer) && exit_code != 0 ? exit_code : 1
        upload(report_fields(exit_code: code, timed_out:, failure_kind: kind, error_message: clean(message),
                             stderr_tail: stderr_tail))
      end

      def report_fields(exit_code: 0, timed_out: false, failure_kind: nil, error_message: nil, stderr_tail: nil)
        usage = @state["usage"].is_a?(Hash) ? @state["usage"] : {}
        {
          exit_code:, timed_out:, failure_kind:, error_message:, stderr_tail:,
          duration_s: (@state["agent_seconds"].to_f + @state["verify_seconds"].to_f).round(1),
          model: @runner.model, effort: @runner.effort, job_dir: @paths.job_dir,
          input_tokens: usage["input_tokens"].to_i, cached_input_tokens: usage["cached_input_tokens"].to_i,
          output_tokens: usage["output_tokens"].to_i
        }.compact
      end

      def stderr_tail
        turn = @state["turn"].to_i
        Turns.stderr_tail(@paths.stderr(turn)).presence if turn > 0
      end

      def upload(fields, result_path: nil, files: {})
        kind, message = withheld(fields, result_path, files)
        if kind
          fields = report_fields(exit_code: fields[:exit_code].nonzero? || 1, failure_kind: kind, error_message: clean(message))
          result_path = nil
          files = {}
        end
        report = Report.new(kind: :upload, fields:, result_path:, files:)
        finish(report)
        say(fields[:failure_kind] ? "failed, #{fields[:failure_kind]}: #{fields[:error_message]}" : "done, result ready")
        report
      end

      # -> [kind, message] when nothing may be uploaded, else nil
      def withheld(fields, result_path, files)
        secrets = @home.secrets(@paths.home)
        return [ "processor", "no token value to check the upload against" ] unless LeakCheck.usable?(secrets)

        checked = files.merge(text_files(fields))
        checked["result.json"] = result_path if result_path
        unreadable = checked.keys.find { |name| !plain_file?(checked[name]) }
        return [ "processor", "leak check can not read #{unreadable}" ] if unreadable

        name = LeakCheck.hit(checked, secrets)
        [ "leak", "token found in #{name}" ] if name
      rescue StandardError => e
        [ "processor", "leak check failed: #{e.class}: #{e.message}" ]
      end

      def text_files(fields)
        fields.slice(:error_message, :stderr_tail).compact.to_h do |name, text|
          path = File.join(@paths.ctl_dir, "upload-#{name}.txt")
          File.binwrite(path, text)
          [ name.to_s, path ]
        end
      end

      def plain_file?(path)
        File.lstat(path).file? && File.readable?(path)
      rescue SystemCallError
        false
      end

      # the report is kept, parked, until the server has it: a processor killed before the upload leaves a job the
      # next claim of the thread uploads. The token-bearing job home and the scratch go now.
      def finish(report)
        remove(@paths.home)
        SCRATCH.each { |name| remove(File.join(@paths.job_dir, name)) }
        save_report(report)
        mark_parked
        @state["stage"] = "upload"
        @state["parked_reason"] = AWAITING_UPLOAD
        save
      end

      def save_report(report)
        data = { "kind" => report.kind.to_s, "fields" => report.fields, "result_path" => report.result_path,
                 "files" => report.files }
        tmp = "#{@paths.report}.tmp"
        File.open(tmp, File::WRONLY | File::CREAT | File::TRUNC, 0o600) do |f|
          f.write(JSON.pretty_generate(data))
          f.fsync
        end
        File.rename(tmp, @paths.report)
      rescue SystemCallError, IOError, JSON::GeneratorError => e
        say("report not saved: #{e.message}")
      end

      # the report of a run parked at its upload, or a processor failure when it lost a file
      def saved_report
        data = JSON.parse(File.read(@paths.report))
        fields, result_path, files = data.values_at("fields", "result_path", "files") if data.is_a?(Hash)
        unless fields.is_a?(Hash) && (result_path.nil? || result_path.is_a?(String)) && files.is_a?(Hash) &&
               files.values.all?(String)
          return failure("processor", "the saved report is not usable")
        end

        checked = files.dup
        checked["result.json"] = result_path if result_path
        gone = checked.keys.find { |name| !plain_file?(checked[name]) }
        return failure("processor", "#{gone} of the saved report is gone") if gone

        say("uploading the saved report")
        Report.new(kind: :upload, fields: fields.transform_keys(&:to_sym), result_path:, files:)
      rescue SystemCallError, IOError, JSON::ParserError => e
        failure("processor", "the saved report can not be read: #{e.message}")
      end

      def mark_uploaded(status)
        FileUtils.rm_rf(@paths.uploaded)
        File.open(@paths.uploaded, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o644) do |f|
          f.write("run #{@state["server_run_id"]} #{status}\n")
        end
      rescue SystemCallError, IOError => e
        say("uploaded marker not written: #{e.message}")
      end

      def remove(path)
        FileUtils.rm_rf(path)
        say("could not remove #{path}") if File.exist?(path) || File.symlink?(path)
      end

      def clean(text)
        text && Turns.sanitize(text)[0, MESSAGE_CHARS]
      end

      def tidy(text)
        line = Turns.sanitize(text).lines.first.to_s.strip
        secrets.each { |secret| line = line.gsub(secret, "[token]") }
        line.gsub(/[[:cntrl:]]/, " ")[0, SAY_CHARS]
      end

      def secrets
        @home.secrets(@paths.home)
      rescue StandardError
        []
      end

      def say(line)
        @say.call(tidy(line))
      end
    end
  end
end
