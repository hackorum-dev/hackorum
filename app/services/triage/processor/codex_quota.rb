require "json"
require "time"

module Triage
  module Processor
    class CodexQuota
      Bucket = Struct.new(:id, :remaining, :reset_at, :window_minutes)

      TAIL_BYTES = 1024 * 1024
      FIVE_HOUR_MINUTES = 300

      def initialize(config:, codex_home:, root: nil)
        @config = config
        @codex_home = codex_home
        @root = root.to_s
      end

      def read
        file = @codex_home.newest_session or return {}
        tail = read_tail(file) or return {}
        tail.lines.reverse_each do |line|
          buckets = parse_line(line)
          return buckets if buckets
        end
        {}
      end

      def missing(_buckets) = []

      def decide(buckets, now: Time.now.utc)
        five, weekly = buckets.values.partition { |b| b.window_minutes <= FIVE_HOUR_MINUTES }
        weekly = weekly.min_by(&:remaining)
        five = five.min_by(&:remaining)
        if weekly && weekly.remaining < @config.min_weekly && weekly.reset_at > now
          return [ :stop, "weekly limit: #{percent(weekly)}% left, resets #{weekly.reset_at.iso8601}" ]
        end
        if five && five.remaining < @config.min_5h && five.reset_at > now
          at = [ five.reset_at + 60, now + Quota::MAX_WAIT_S ].min
          return [ :wait, at, "5-hour limit: #{percent(five)}% left, resets #{five.reset_at.iso8601}" ]
        end

        [ :go ]
      end

      private

      def percent(bucket) = (bucket.remaining * 100).floor

      def read_tail(path)
        File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
          return unless f.stat.file?

          f.seek([ f.size - TAIL_BYTES, 0 ].max)
          text = f.read(TAIL_BYTES).to_s.force_encoding(Encoding::UTF_8).scrub
          f.pos.zero? || f.size <= TAIL_BYTES ? text : text.sub(/\A[^\n]*\n/, "")
        end
      rescue SystemCallError
        nil
      end

      def parse_line(line)
        return unless line.include?("rate_limits")

        data = JSON.parse(line)
        payload = data["payload"] if data.is_a?(Hash)
        return unless payload.is_a?(Hash) && payload["type"] == "token_count"

        limits = payload["rate_limits"]
        return unless limits.is_a?(Hash)

        buckets = {}
        %w[primary secondary].each do |id|
          bucket = build(id, limits[id]) or next
          buckets[id] = bucket
        end
        buckets unless buckets.empty?
      rescue JSON::ParserError
        nil
      end

      def build(id, raw)
        return unless raw.is_a?(Hash)

        used, reset, window = raw.values_at("used_percent", "resets_at", "window_minutes")
        return unless used.is_a?(Numeric) && reset.is_a?(Numeric) && window.is_a?(Integer) && window.positive?

        Bucket.new(id, (1.0 - used / 100.0).clamp(0.0, 1.0), Time.at(reset).utc, window)
      rescue RangeError, FloatDomainError
        nil
      end
    end
  end
end
