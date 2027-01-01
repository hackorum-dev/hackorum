module Stats
  module Cache
    # bump when a stats definition changes
    VERSION = 8
    OPEN_TTL = 1.hour

    def self.invalidate!
      MailStatsRefresh.upsert({ name: MailStatsRefresh::CACHE, token: SecureRandom.hex(16) }, unique_by: :name)
    end

    def self.generation
      token = MailStatsRefresh.where(name: MailStatsRefresh::CACHE).pick(:token)
      token ? "#{VERSION}-#{token}" : VERSION
    end
    private_class_method :generation

    def self.enabled? = !Rails.env.development?

    def self.fetch(period, tab, **extra, &block)
      return yield unless enabled?

      options = period.closed? ? { expires_in: 24.hours } : { expires_in: OPEN_TTL, race_condition_ttl: 1.minute }
      fetch_locked(key(period, tab, extra), **options, &block)
    end

    def self.fetch_locked(key, **options, &block)
      return Rails.cache.fetch(key, **options, &block) unless WebDatabaseBudget.current

      hit = Rails.cache.read(key)
      return hit unless hit.nil?

      # The lock lives on primary. Solid Cache commits each finished component
      # on its own connection even if the outer trend runs out of time.
      id = Digest::SHA256.digest(ActiveSupport::Cache.expand_cache_key(key)).unpack1("q>")
      ActiveRecord::Base.transaction do
        locked = ActiveRecord::Base.uncached do
          ActiveRecord::Base.connection.select_value("SELECT pg_try_advisory_xact_lock(#{id})")
        end
        raise WebDatabaseBudget::Busy unless locked

        # A request-local miss can predate another worker's completed fill.
        cache = Rails.cache
        fetch = -> { cache.fetch(key, **options, &block) }
        cache.respond_to?(:with_local_cache) ? cache.with_local_cache(&fetch) : fetch.call
      end
    end
    private_class_method :fetch_locked

    def self.delete(period, tab, **extra)
      Rails.cache.delete(key(period, tab, extra))
    end

    # a trend always ends in an open period
    def self.fetch_trend(kind, &block)
      return yield unless enabled?

      fetch_locked(trend_key(kind), expires_in: OPEN_TTL, race_condition_ttl: 1.minute, &block)
    end

    def self.delete_trend(kind)
      Rails.cache.delete(trend_key(kind))
    end

    # list pages always end in an open period
    def self.fetch_lists(tab, key, &block)
      return yield unless enabled?

      fetch_locked(lists_key(tab, key), expires_in: OPEN_TTL, race_condition_ttl: 1.minute, &block)
    end

    def self.delete_lists(tab, key)
      Rails.cache.delete(lists_key(tab, key))
    end

    def self.lists_key(tab, key) = [ "stats", generation, "lists", tab.to_s, *key ]
    private_class_method :lists_key

    def self.trend_key(kind) = [ "stats", generation, "trend", kind.to_s ]
    private_class_method :trend_key

    def self.key(period, tab, extra)
      [ "stats", generation, period.kind.to_s, period.key, tab.to_s, extra.sort ]
    end
    private_class_method :key
  end
end
