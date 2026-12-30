# For specs without transactional tests: two sessions that want the same rows.
module RaceHelper
  # Runs first, keeps its transaction open until second waits for a lock.
  # Returns the result or the exception of both.
  def race(first, second)
    held = Queue.new
    release = Queue.new
    leading = in_session do
      ActiveRecord::Base.transaction do
        first.call.tap do
          held << true
          release.pop
        end
      end
    ensure
      held << true
    end
    held.pop
    pids = Queue.new
    following = in_session(pids, &second)
    wait_until_blocked(pids.pop)
    release << true
    [ leading.value, following.value ]
  ensure
    release << true
  end

  # Starts all actions while the record is locked by somebody else, yields
  # when all of them wait, then lets them go.
  def queue_up_behind(record, *actions)
    held = Queue.new
    release = Queue.new
    holder = in_session do
      record.class.transaction do
        record.class.lock.find(record.id)
        held << true
        release.pop
      end
    end
    held.pop
    sessions = actions.map do |action|
      pids = Queue.new
      in_session(pids, &action).tap { wait_until_blocked(pids.pop) }
    end
    yield
    release << true
    holder.join
    sessions.map(&:value)
  ensure
    release << true
  end

  def locked_elsewhere?(record)
    record.class.lock("FOR UPDATE SKIP LOCKED").where(id: record.id).empty?
  end

  private

  # with the query cache, like a request
  def in_session(pids = Queue.new)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        pids << connection.select_value("SELECT pg_backend_pid()")
        ActiveRecord::Base.cache { yield }
      rescue StandardError => e
        e
      end
    end
  end

  def wait_until_blocked(pid)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    until ActiveRecord::Base.lease_connection.select_value(<<~SQL)
      SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE pid = #{Integer(pid)} AND wait_event_type = 'Lock')
    SQL
      raise "pid #{pid} never blocked" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.02
    end
  end
end
