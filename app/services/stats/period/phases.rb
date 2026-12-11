module Stats
  class Period
    # Time structure of one period for the strips: the phase windows, the
    # zero-fill buckets, the commitfest bands and the release events.
    class Phases
      MAX_BAND_DAYS = 90

      attr_reader :gran

      def initialize(period, gran:)
        @period = period
        @gran = gran
      end

      def windows = @period.windows

      def phase_at(time) = @period.phase_at(time)

      def events = @period.events

      def buckets
        @buckets ||= begin
          cursor = truncate(@period.start)
          last = truncate(@period.end_at - 1.second)
          list = []
          while cursor <= last
            list << { start: cursor, label: label(cursor), phase: phase_at(cursor) }
            cursor = step(cursor)
          end
          list
        end
      end

      def truncate(time)
        gran == "month" ? time.beginning_of_month : time.beginning_of_week(:monday)
      end

      def label(time)
        gran == "month" ? time.strftime("%b %Y") : time.strftime("%Y-%m-%d")
      end

      def index_of(time)
        @index ||= buckets.each_with_index.to_h { |b, i| [ b[:start], i ] }
        @index[truncate(time.in_time_zone)]
      end

      # times -> per-bucket counts
      def fill(times)
        values = Array.new(buckets.size, 0)
        times.each { |t| i = index_of(t) and values[i] += 1 }
        values
      end

      def windows_h
        windows.map { |from, to, phase| { from: from.utc.iso8601, to: to.utc.iso8601, phase: phase.to_s } }
      end

      # what every strip chart draws behind its series
      def frame
        { gran: gran, buckets: buckets, windows: windows_h,
          bands: bands.map { |b| { from: b[:from].iso8601, to: b[:to].iso8601, label: b[:label] } },
          events: events.map { |e| { at: e[:at].utc.iso8601, label: e[:label] } } }
      end

      # [[time, key]] -> one series per top key by count, the rest summed
      # into other; `apart` gets its own folded series after other
      def ranked_series(pairs, top:, other:, apart: nil, name: ->(key) { key })
        folded = [ other, apart ].compact
        ranked = (pairs.map(&:last) - folded).tally.sort_by { |k, n| [ -n, name.call(k).to_s ] }.first(top).map(&:first)
        values = (ranked + folded).to_h { |k| [ k, Array.new(buckets.size, 0) ] }
        pairs.each do |time, key|
          i = index_of(time) or next
          values[values.key?(key) ? key : other][i] += 1
        end
        ranked.map { |k| { label: name.call(k), values: values[k], fold: false } } +
          folded.map { |k| { label: k, values: values[k], fold: true } }
      end

      def bands
        Commitfest.where("end_date >= ? AND start_date <= ?", @period.start.to_date, (@period.end_at - 1.second).to_date)
                  .where("end_date - start_date <= ?", MAX_BAND_DAYS)
                  .order(:start_date)
                  .map { |cf| { from: cf.start_date, to: cf.end_date, label: cf.name } }
      end

      private

      def step(time)
        gran == "month" ? time.next_month : time + 7.days
      end
    end
  end
end
