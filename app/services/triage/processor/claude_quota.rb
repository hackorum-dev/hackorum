require "time"

module Triage
  module Processor
    class ClaudeQuota
      include WindowDecide

      def initialize(config:, claude_home:)
        @config = config
        @claude_home = claude_home
      end

      def read
        @claude_home.limits.each_with_object({}) do |(type, raw), buckets|
          bucket = build(type, raw) or next
          buckets[type] = bucket
        end
      end

      def missing(_buckets) = []

      private

      def window_minutes(type)
        return FIVE_HOUR_MINUTES if type == "five_hour"

        10_080 if type == "seven_day" || type.start_with?("seven_day_")
      end

      def build(type, raw)
        minutes = window_minutes(type) or return
        return unless raw.is_a?(Hash)

        used, reset, status = raw.values_at("utilization", "resets_at", "status")
        return unless reset.is_a?(Integer)

        remaining =
          if status == "rejected" then 0.0
          elsif used.is_a?(Numeric) then (1.0 - used).clamp(0.0, 1.0)
          end
        return unless remaining

        CodexQuota::Bucket.new(type, remaining, Time.at(reset).utc, minutes)
      rescue RangeError, FloatDomainError
        nil
      end
    end
  end
end
