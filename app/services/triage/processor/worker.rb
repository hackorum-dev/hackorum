require "fileutils"

module Triage
  module Processor
    class Worker < Lineage::Processor::Worker
      COUNTED_FAILURE_KINDS = %w[processor agent schema].freeze
      SERVER_FAILURE_KINDS = (COUNTED_FAILURE_KINDS + %w[ingest]).freeze
      FAILED_STATUSES = %w[failed timeout].freeze
      MAX_FAILED_RUNS = 5
      MAX_REFUSALS = 3
      WAIT_SLICE_S = 30
      DOWNLOAD = "download.tar.gz".freeze

      class Heartbeat
        JOIN_S = 15

        def initialize(client:, run_id:, interval:, runner:, say:)
          @client = client
          @run_id = run_id
          @interval = interval
          @runner = runner
          @say = say
          @wake = Thread::Queue.new
          @lost = false
        end

        def lost? = @lost

        def start
          @thread = Thread.new { beat }
          self
        end

        def stop
          return unless @thread

          @wake << :stop
          @thread.kill unless @thread.join(JOIN_S)
          @thread.join
        rescue StandardError
          nil
        ensure
          @thread = nil
        end

        private

        def beat
          until @wake.pop(timeout: @interval)
            break unless send_one
          end
        end

        # -> false once the claim is gone
        def send_one
          @client.heartbeat(@run_id)
          true
        rescue Client::Conflict => e
          @lost = true
          @say.call("run #{@run_id} lost its claim (#{e.message}), aborting the job")
          @runner.abort!
          false
        rescue StandardError => e
          @say.call("heartbeat of run #{@run_id} failed: #{e.message}")
          true
        end
      end

      def initialize(client:, config:, root:, runner:, quota:, worker_name:, stop:, job_factory:, phases: nil,
                     say: ->(_) { }, lock: Triage::Box::Lock, sleeper: nil,
                     adopt: ->(paths, run_id) { Job.adopt!(paths, run_id:) }, free_space: FreeSpace.method(:gb),
                     sandbox_check: nil, heartbeat_s: config.heartbeat_s, crew: nil, **retry_options)
        raise ArgumentError, "crew.drain must be the stop flag" unless crew.nil? || crew.drain.equal?(stop)

        super(client:, runner:, jobs_root: File.join(root, "jobs"), worker_name:, stop:, phases:, say:,
              completer: ->(_) { }, **retry_options)
        @crew = crew || Crew.new(drain: stop)
        @config = config
        @root = root.to_s
        @quota = quota
        @job_factory = job_factory
        @lock = lock
        @sleeper = sleeper
        @adopt = adopt
        @free_space = free_space
        @sandbox_check = sandbox_check
        @heartbeat_s = heartbeat_s
        @failed_runs = 0
        @refusals = 0
      end

      def run_one
        return Outcome.new(kind: :stopped) if @stop.set?

        tally(@lock.hold(@root) { locked })
      rescue Triage::Box::Lock::Busy => e
        halt("box is busy: #{e.message}", error: e.message)
      end

      private

      def tally(outcome)
        return outcome unless %i[done refused].include?(outcome.kind)

        @refusals = outcome.kind == :done ? @crew.reset(:refusals) : @crew.bump(:refusals)
        return outcome if @refusals < MAX_REFUSALS

        halt("#{@refusals} runs refused in a row, stopping", claim: outcome.claim, error: outcome.error)
      end

      def locked
        gated = gate || low_space || unsandboxed
        return gated if gated
        return Outcome.new(kind: :stopped) if @stop.set?

        claim = with_retries("claim") { @client.claim(worker: @worker_name, phases: @phases) }
        return empty unless claim
        return drop(claim) if @stop.set?

        @beat = Heartbeat.new(client: @client, run_id: claim.run_id, interval: @heartbeat_s, runner: @runner,
                              say: @say).start
        ran = work(claim)
        return ran if ran.is_a?(Outcome)

        job, report = ran
        stop_heartbeat
        return lost(claim, job, report) if @beat.lost?

        handle(claim, job, report)
      rescue Client::Error => e
        give_up(claim, "server error: #{e.message}")
      rescue StandardError => e
        give_up(claim, "#{e.class}: #{e.message}")
      ensure
        stop_heartbeat
        @beat = nil
        @crew.release(@used) if @used
        @used = nil
      end

      # -> nil to claim, or the Outcome that ends run_one
      def gate
        loop do
          verdict, detail, why = quota_verdict
          case verdict
          when :stop
            return halt("quota: #{detail}, stopping", error: detail)
          when :wait
            return halt("quota: #{why}, stopping (on_limit stop)", error: why) if @config.on_limit == "stop"

            @say.call("quota: #{why}, waiting until #{detail.getutc.iso8601}")
            return Outcome.new(kind: :stopped, error: why) unless wait_until(detail)
          else
            return nil
          end
        end
      rescue NoLogin => e
        halt(e.message, error: e.message)
      end

      def quota_verdict
        buckets = @quota.read
        missing = @quota.missing(buckets)
        if missing.any? && @crew.first?(:missing_buckets)
          @say.call("quota buckets #{missing.join(", ")} not reported, they are not gated")
        end
        @quota.decide(buckets)
      rescue Quota::Error => e
        @say.call("quota check failed, going on: #{e.message}")
        [ :go ]
      end

      # -> nil, or the Outcome that stops before a claim
      def low_space
        return nil if @config.min_free_gb.zero?

        free = @free_space.call(@root)
        return nil if free >= @config.min_free_gb

        @crew.stop.set!
        halt("only #{free.floor} GB free under #{@root}, stopping", error: "only #{free.floor} GB free")
      rescue FreeSpace::Error, SystemCallError => e
        @say.call("free space under #{@root} not known, going on: #{e.message}")
        nil
      end

      # once per crew, before the first claim: -> nil, or the Outcome that stops
      def unsandboxed
        return nil if @sandbox_check.nil?

        result = @crew.once(:sandbox) { @sandbox_check.call }
        if result.ok?
          @say.call("#{@runner.name}'s sandbox holds: #{result.lines.join(" ")}") if @crew.first?(:sandbox_holds)
          return nil
        end
        failing = [ result.failing.join(" "), result.error ].compact.join("; ")
        halt("#{@runner.name}'s sandbox does not hold: #{failing}; run task triage-sandboxtest",
             error: "sandbox check failed: #{failing}")
      rescue NoLogin => e
        halt(e.message, error: e.message)
      end

      def wait_until(at)
        left = at - Time.now.utc
        while left > 0
          return false if @stop.set?

          step = [ left, WAIT_SLICE_S ].min
          @sleeper ? @sleeper.call(step) : pause(step)
          left -= step
        end
        !@stop.set?
      end

      def empty
        parked = @lock.parked(@root).count { |dir| !@crew.in_use?(dir) }
        if parked > 0 && @crew.first?(:parked_notice)
          @say.call("queue is empty; #{parked} parked job(s) stay on disk and block triage-refresh: " \
                    "--drop-parked removes them")
        end
        Outcome.new(kind: :empty)
      end

      def stop_heartbeat
        @beat&.stop
      end

      # -> [job, report], or the Outcome that ends the run
      def work(claim)
        adopted = take_over(claim)
        paths = adopted || use(Paths.new(root: @root, topic_id: claim.topic_id, run_id: claim.run_id).create!)
        tar = download(claim, paths) unless adopted
        return tar if tar.is_a?(Outcome)
        return lost(claim) if @beat.lost?

        job = @job_factory.call(paths:, claim:)
        [ job, adopted ? job.resume : job.run(tar) ]
      end

      # -> the Paths of the parked job taken over, or nil. A dir in use by the crew is not touched. A parked job of
      # another thread stays until its marker is parked_keep_s old, it may wait for a claim hidden by a stale one;
      # every other parked job is removed.
      def take_over(claim)
        @crew.exclusively do
          mine = nil
          @lock.parked(@root).each do |dir|
            next if @crew.in_use?(dir)

            paths = parked_paths(dir) or next
            state = Job.parked_state(paths)
            if mine.nil? && same_thread?(paths, state, claim)
              mine = [ paths, dir ]
            elsif state && paths.topic_id != claim.topic_id.to_s && young?(paths)
              waits = @crew.first?([ :waiting, paths.topic_id ])
              @say.call("a parked job of thread #{paths.topic_id} waits for its thread") if waits
            else
              @say.call("removing parked run #{paths.run_id} of topic #{paths.topic_id}")
              remove_run(paths)
            end
          end
          adopt(claim, *mine) if mine
        end
      end

      # registered as listed: Paths.from_job_dir resolves symlinks, peers check the listed form
      def adopt(claim, paths, dir)
        @say.call("taking over parked run #{paths.run_id} of topic #{paths.topic_id} as run #{claim.run_id}")
        use(@adopt.call(paths, claim.run_id), dir)
      end

      def use(paths, dir = paths.job_dir)
        @crew.use(dir)
        @used = dir
        paths
      end

      def young?(paths)
        Time.now - File.lstat(paths.parked).mtime < @config.parked_keep_s
      rescue SystemCallError
        true
      end

      def parked_paths(dir)
        Paths.from_job_dir(@root, dir)
      rescue ArgumentError, SystemCallError => e
        @say.call("parked dir #{dir} left alone: #{e.message}")
        nil
      end

      def same_thread?(paths, state, claim)
        topic = claim.topic_id.to_s
        !state.nil? && paths.topic_id == topic && state["topic_id"].to_s == topic &&
          state["prompt_version"] == claim.prompt_version
      end

      def remove_run(paths)
        paths.remove!
      rescue Paths::Error, SystemCallError => e
        @say.call("run #{paths.run_id} of topic #{paths.topic_id} not removed: #{e.message}")
      end

      # -> the tarball, or the Outcome that ends the run; a refused bundle fails the run on the server for good
      def download(claim, paths)
        tar = fetch_bundle(claim, File.join(paths.ctl_dir, DOWNLOAD))
        return tar if tar && !@stop.set?

        drop(claim, paths)
      rescue Client::Conflict => e
        halt("bundle of run #{claim.run_id} refused, stopping: #{e.message}", claim:, error: e.message)
      rescue Client::Error
        raise unless @stop.set?

        drop(claim, paths)
      end

      # a stop between the claim and the job: the run gives back its claim and leaves nothing behind
      def drop(claim, paths = nil)
        release(claim)
        remove_run(paths) if paths
        Outcome.new(kind: :stopped, claim:, status: "aborted")
      end

      # a finished report has nowhere to go: the server dropped the claim
      def lost(claim, job = nil, report = nil)
        message = "run #{claim.run_id} is no longer claimed"
        @say.call("#{message}, nothing uploaded")
        job.uploaded!("refused") if report&.kind == :upload
        Outcome.new(kind: :refused, claim:, error: message)
      end

      def handle(claim, job, report)
        case report.kind
        when :upload
          deliver(claim, job, report)
        when :parked, :stopped
          @say.call("run #{claim.run_id} #{report.kind}: #{report.reason}, releasing the claim")
          @stop.set!
          release(claim)
          Outcome.new(kind: :stopped, claim:, status: report.kind.to_s, error: report.reason)
        else
          raise ArgumentError, "unknown report kind #{report.kind.inspect}"
        end
      end

      # a stop does not cut the retries short: the result is finished
      def deliver(claim, job, report)
        fields = report.fields
        reply = with_retries("upload of run #{claim.run_id}", stoppable: false) do
          @client.submit_result(claim.run_id, fields, result_path: report.result_path, files: report.files || {})
        end
        job.uploaded!(reply["status"])
        done = { claim:, status: reply["status"], duration_s: fields[:duration_s], error: reply["error"] }
        # a refused thread says nothing about the processor: neither streak moves
        unless fields[:failure_kind] == "refused"
          kind = count_failure(reply, fields)
          failed = FAILED_STATUSES.include?(reply["status"])
          @failed_runs = failed ? @crew.bump(:failed_runs) : @crew.reset(:failed_runs)
        end
        return halt("#{@failures} #{kind} failures in a row, stopping", **done) if @failures >= @max_failures
        if @failed_runs >= MAX_FAILED_RUNS
          return halt("#{@failed_runs} failed runs in a row, stopping: look at them before going on", **done)
        end

        Outcome.new(kind: :done, **done)
      rescue Client::Conflict => e
        @say.call("the server already has a result for run #{claim.run_id} or dropped the claim: #{e.message}")
        job.uploaded!("refused")
        Outcome.new(kind: :refused, claim:, duration_s: fields[:duration_s], error: e.message)
      rescue Client::Error => e
        job.park_upload!(e.message)
        @stop.set!
        release(claim)
        @say.call("upload of run #{claim.run_id} failed (#{e.message}): the result is kept and goes out with the next " \
                  "claim of topic #{claim.topic_id} (the claim was released)")
        Outcome.new(kind: :stopped, claim:, error: e.message)
      end

      def count_failure(reply, fields)
        kind = super
        @failures = kind ? @crew.bump(:failures) : @crew.reset(:failures)
        kind
      end

      def release(claim)
        stop_heartbeat
        super
      end

      def give_up(claim, message)
        @say.call(message)
        @stop.set!
        release(claim) if claim
        Outcome.new(kind: :stopped, claim:, error: message)
      end

      def halt(message, **outcome)
        @say.call(message)
        @stop.set!
        Outcome.new(kind: :stopped, **outcome)
      end
    end
  end
end
