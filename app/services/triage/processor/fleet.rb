module Triage
  module Processor
    class Fleet
      Lane = Struct.new(:worker, :wiring, keyword_init: true)

      # build: ->(stop:, say:) { Wiring.per_job(...) }; with more than one lane each says its index first
      def self.lanes(count:, crew:, say:, worker_name:, build:, **worker_options)
        Array.new(count) do |i|
          lane_say = count > 1 ? ->(line) { say.call("w#{i}: #{line}") } : say
          jobs = build.call(stop: crew.stop, say: lane_say)
          check = jobs.set.sandbox_check && -> { jobs.set.sandbox_check.call }
          worker = Worker.new(
            client: jobs.set.client, root: jobs.set.root, runner: jobs.runner, quota: jobs.quota,
            job_factory: jobs.job_factory, worker_name: count == 1 ? worker_name : "#{worker_name}-#{i}",
            stop: crew.drain, crew:, say: lane_say, sandbox_check: check, **worker_options
          )
          Lane.new(worker:, wiring: jobs)
        end
      end

      def initialize(lanes:, crew:, say:, limit: nil)
        @lanes = lanes
        @crew = crew
        @say = say
        @limit = limit
        @mutex = Mutex.new
        @done = 0
        @in_flight = 0
      end

      def run
        @lanes.each_with_index.map { |lane, i| Thread.new { work(lane, i) } }.each(&:join)
        @done
      end

      # trap-safe: no mutex
      def abort!
        @lanes.each { |lane| lane.wiring.set.box.abort! }
      end

      private

      def work(lane, index)
        loop do
          break unless reserve

          outcome = begin
            lane.worker.run_one
          rescue Exception
            release
            raise
          end
          lane.wiring.renew!
          n = settle(outcome)
          report(outcome, n)
          break unless %i[done refused].include?(outcome.kind)
        end
      rescue => e
        @crew.drain.set!
        @say.call("worker #{index}: #{e.class}: #{e.message}")
      end

      def reserve
        @mutex.synchronize do
          next false if @limit && @done + @in_flight >= @limit

          @in_flight += 1
          true
        end
      end

      def release = @mutex.synchronize { @in_flight -= 1 }

      def settle(outcome)
        @mutex.synchronize do
          @in_flight -= 1
          @done += 1 if outcome.kind == :done
          @done
        end
      end

      def report(outcome, n)
        case outcome.kind
        when :done
          @say.call(format("[%d] topic %d run %d: %s %s %s", n, outcome.claim.topic_id, outcome.claim.run_id, outcome.status,
                           outcome.duration_s ? "#{outcome.duration_s.round}s" : "", outcome.error.to_s.lines.first.to_s.strip))
        when :refused
          @say.call(format("refused topic %d run %d: %s", outcome.claim.topic_id, outcome.claim.run_id, outcome.error.to_s.lines.first.to_s.strip))
        end
      end
    end
  end
end
