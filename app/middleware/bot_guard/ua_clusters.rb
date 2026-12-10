class BotGuard
  class UaClusters
    def initialize(settings, max_uas: 2000)
      @settings = settings
      @max_uas = max_uas
      @mutex = Mutex.new
      @uas = {}
    end

    def observe(ua, bucket, now)
      @mutex.synchronize do
        entry = @uas.delete(ua) || { buckets: {}, flagged_until: nil }
        @uas[ua] = entry
        @uas.shift while @uas.size > @max_uas
        expire(ua, entry, now)

        cutoff = now - @settings.cluster_window
        entry[:buckets].delete_if { |_, seen| seen < cutoff }
        entry[:buckets][bucket] = now
        next false if flagged_at?(entry, now)
        next false unless entry[:buckets].size > @settings.cluster_ips

        entry[:flagged_until] = now + @settings.flag_for
        true
      end
    end

    def flagged?(ua, now)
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
      Rails.logger.info("bot_guard unflagged ua=#{ua.inspect}")
    end

    def flagged_at?(entry, now)
      !entry[:flagged_until].nil? && entry[:flagged_until] > now
    end
  end
end
