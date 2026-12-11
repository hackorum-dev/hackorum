module Triage
  module Processor
    module WindowDecide
      FIVE_HOUR_MINUTES = 300
      MAX_WAIT_S = 5 * 3600 + 600

      def decide(buckets, now: Time.now.utc)
        five, weekly = buckets.values.partition { |b| b.window_minutes <= FIVE_HOUR_MINUTES }
        weekly = weekly.min_by(&:remaining)
        five = five.min_by(&:remaining)
        if weekly && weekly.remaining < @config.min_weekly && weekly.reset_at > now
          return [ :stop, "weekly limit: #{percent(weekly)}% left, resets #{weekly.reset_at.iso8601}" ]
        end
        if five && five.remaining < @config.min_5h && five.reset_at > now
          at = [ five.reset_at + 60, now + MAX_WAIT_S ].min
          return [ :wait, at, "5-hour limit: #{percent(five)}% left, resets #{five.reset_at.iso8601}" ]
        end

        [ :go ]
      end

      private

      def percent(bucket) = (bucket.remaining * 100).floor
    end
  end
end
