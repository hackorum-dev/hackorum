module Triage
  module Processor
    class ContainerRun
      Result = Struct.new(:exit_code, :timed_out, :aborted, :duration_s, keyword_init: true)

      KILL_LIMIT = 20

      def initialize(engine:, kill_grace: 10, poll: 1.0, kill: nil, sleeper: ->(seconds) { sleep seconds })
        @kill_grace = kill_grace
        @poll = poll
        @kill = kill || default_kill(engine)
        @sleeper = sleeper
        @aborted = false
      end

      def abort!
        @aborted = true
      end

      def call(argv, name:, timeout:, out:, err:, stdin: File::NULL)
        raise ArgumentError, "timeout must be a positive number" unless timeout.is_a?(Numeric) && timeout.positive?
        return Result.new(exit_code: nil, timed_out: false, aborted: true, duration_s: 0.0) if @aborted

        started = now
        deadline = started + timeout
        pid = Process.spawn(*argv, pgroup: true, in: stdin, out: [ out, "w" ], err: [ err, "w" ])
        status = nil
        begin
          status, timed_out, aborted = wait(pid, name, deadline)
        ensure
          cleanup(pid, name) unless status
        end
        Result.new(exit_code: exit_code(status), timed_out:, aborted:, duration_s: (now - started).round(1))
      end

      private

      def wait(pid, name, deadline)
        term_at = nil
        killed = false
        timed_out = false
        aborted = false
        loop do
          _, status = Process.wait2(pid, Process::WNOHANG)
          return [ status, timed_out, aborted ] if status

          t = now
          if term_at.nil? && (@aborted || t > deadline)
            aborted = @aborted
            timed_out = !aborted
            term_at = t
            kill_container(name)
            kill_group("TERM", pid)
          elsif term_at && !killed && t > term_at + @kill_grace
            kill_container(name)
            kill_group("KILL", pid)
            killed = true
          end
          @sleeper.call(@poll)
        end
      end

      def cleanup(pid, name)
        kill_container(name)
        kill_group("KILL", pid)
        Process.wait(pid)
      rescue Errno::ECHILD
        nil
      end

      def default_kill(engine)
        lambda do |name|
          pid = Process.spawn(engine, "kill", name, pgroup: true, in: File::NULL, out: File::NULL, err: File::NULL)
          limit = now + KILL_LIMIT
          loop do
            _, status = Process.wait2(pid, Process::WNOHANG)
            return status.success? if status

            if now > limit
              kill_group("KILL", pid)
              Process.wait(pid)
              return false
            end
            sleep 0.05
          end
        end
      end

      def kill_container(name)
        @kill.call(name)
      rescue StandardError
        nil
      end

      def kill_group(sig, pid)
        Process.kill(sig, -pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end

      def exit_code(status)
        return status.exitstatus if status.exitstatus
        status.termsig ? 128 + status.termsig : nil
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
