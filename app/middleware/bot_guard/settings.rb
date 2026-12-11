class BotGuard
  Settings = Data.define(
    :mode, :cluster_mode, :cluster_window, :flag_for,
    :nonmember_cap, :untrusted_cap, :low_cap, :cluster_ips,
    :regular_rpm, :crawler_rpm, :min_versions,
    :pow_bits, :verify_ttl, :visitor_cap, :verify_ua_mode, :verify_ua_max, :verify_ua_ips
  )

  class Settings
    DEFAULT_MIN_VERSIONS = "chrome:131,edge:131,firefox:133,safari:18".freeze
    MODES = {
      "off" => :off, "false" => :off, "0" => :off, "no" => :off,
      "on" => :on, "true" => :on, "1" => :on, "yes" => :on,
      "log" => :log
    }.freeze
    WARNED = Set.new
    WARN_LOCK = Mutex.new

    def self.from_env(env = ENV, max_threads: Integer(env.fetch("RAILS_MAX_THREADS", 3)))
      int = ->(key, default) { Integer(env[key].to_s, exception: false) || default }

      nonmember = [ max_threads - int.("BOT_GUARD_RESERVE", 1), 1 ].max
      untrusted = int.("BOT_GUARD_UNTRUSTED", 2).clamp(1, nonmember)
      low = int.("BOT_GUARD_LOW", 1).clamp(1, untrusted)

      new(
        mode: parse_mode("BOT_GUARD", env["BOT_GUARD"], :on),
        cluster_mode: parse_mode("BOT_GUARD_CLUSTER", env["BOT_GUARD_CLUSTER"], :log),
        cluster_window: int.("BOT_GUARD_CLUSTER_WINDOW", 60),
        flag_for: int.("BOT_GUARD_FLAG_FOR", 600),
        nonmember_cap: nonmember,
        untrusted_cap: untrusted,
        low_cap: low,
        cluster_ips: int.("BOT_GUARD_CLUSTER_IPS", 8),
        regular_rpm: int.("BOT_GUARD_REGULAR_RPM", 120),
        crawler_rpm: int.("BOT_GUARD_CRAWLER_RPM", 30),
        min_versions: parse_versions(env["BOT_GUARD_MIN_VERSIONS"].presence || DEFAULT_MIN_VERSIONS),
        pow_bits: int.("BOT_GUARD_POW_BITS", 15),
        verify_ttl: int.("BOT_GUARD_VERIFY_TTL", 604_800),
        visitor_cap: int.("BOT_GUARD_VISITOR_CAP", 2),
        verify_ua_mode: parse_mode("BOT_GUARD_VERIFY_UA", env["BOT_GUARD_VERIFY_UA"], :on),
        verify_ua_max: int.("BOT_GUARD_VERIFY_UA_MAX", 60),
        verify_ua_ips: int.("BOT_GUARD_VERIFY_UA_IPS", 40)
      )
    end

    def self.parse_mode(key, raw, default)
      word = raw.to_s.strip.downcase
      return default if word.empty?

      MODES.fetch(word) do
        warn_once("bot_guard unknown mode #{key}=#{raw.inspect}, using #{default}")
        default
      end
    end

    def self.warn_once(msg)
      return unless WARN_LOCK.synchronize { WARNED.add?(msg) }

      Rails.logger ? Rails.logger.warn(msg) : warn(msg)
    end

    def self.parse_versions(str)
      str.split(",").each_with_object({}) do |pair, h|
        name, ver = pair.split(":", 2).map { |s| s.to_s.strip }
        v = Integer(ver, exception: false)
        h[name.downcase] = v if v && !name.empty?
      end
    end
  end
end
