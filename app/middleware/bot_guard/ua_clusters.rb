class BotGuard
  class UaClusters
    def initialize(window:, ips:, flag_for:, hits: 0, unflag_event: "unflagged", max_uas: 2000)
      @window = window
      @ips = ips
      @flag_for = flag_for
      @hits = hits
      @unflag_event = unflag_event
      @max_uas = max_uas
      @mutex = Mutex.new
      @uas = {}
    end

    def observe(ua, bucket, now)
      return false if UaInfo.oversized?(ua)

      @mutex.synchronize do
        entry = @uas.delete(ua) || { buckets: {}, times: [], flagged_until: nil }
        @uas[ua] = entry
        @uas.shift while @uas.size > @max_uas
        expire(ua, entry, now)

        cutoff = now - @window
        entry[:buckets].delete_if { |_, seen| seen < cutoff }
        entry[:buckets][bucket] = now
        entry[:times].shift while entry[:times].first && entry[:times].first < cutoff
        entry[:times] << now
        entry[:times].shift while entry[:times].size > @hits + 1
        next false if flagged_at?(entry, now)
        next false unless entry[:buckets].size > @ips
        next false unless entry[:times].size > @hits

        entry[:flagged_until] = now + @flag_for
        true
      end
    end

    def flagged?(ua, now)
      return false if UaInfo.oversized?(ua)

      @mutex.synchronize do
        entry = @uas[ua]
        next false if entry.nil?

        expire(ua, entry, now)
        flagged_at?(entry, now)
      end
    end

    def size
      @mutex.synchronize { @uas.size }
    end

    private

    # lazy: logged when the entry is next touched
    def expire(ua, entry, now)
      return if entry[:flagged_until].nil? || entry[:flagged_until] > now

      entry[:flagged_until] = nil
      Rails.logger.info("bot_guard #{@unflag_event} ua=#{ua.inspect}")
    end

    def flagged_at?(entry, now)
      !entry[:flagged_until].nil? && entry[:flagged_until] > now
    end
  end
end
