require "json"
require "time"

module Triage
  module Processor
    class CodexQuota
      include WindowDecide

      Bucket = Struct.new(:id, :remaining, :reset_at, :window_minutes)

      TAIL_BYTES = 1024 * 1024

      def initialize(config:, home:)
        @config = config
        @home = home
      end

      def read
        file = @home.newest_session or return {}
        tail = read_tail(file) or return {}
        tail.lines.reverse_each do |line|
          buckets = parse_line(line)
          return buckets if buckets
        end
        {}
      end

      private

      # the first line of a cut tail is a part of one
      def read_tail(path)
        text = HostFile.read(path, cap: TAIL_BYTES, tail: true).force_encoding(Encoding::UTF_8).scrub
        text.bytesize < TAIL_BYTES ? text : text.sub(/\A[^\n]*\n/, "")
      rescue HostFile::Error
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
