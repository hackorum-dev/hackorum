module FeatureStats
  module Cycles
    OLDEST = 17
    BETA = /\AREL_(\d+)_BETA1\z/

    module_function

    def all
      named + [ last90 ]
    end

    def named
      starts = ReleaseTag.where("name ~ '^REL_[0-9]+_BETA1$'").where.not(released_at: nil)
                         .to_h { |t| [ t.name[BETA, 1].to_i, t.released_at ] }
      return [] if starts.empty?

      newest = starts.keys.max
      (newest + 1).downto(OLDEST).filter_map do |n|
        from = starts[n - 1] or next
        to = n == newest + 1 ? nil : starts[n]
        next if to.nil? && n != newest + 1
        Cycle.new(key: "pg#{n}", label: "PG#{n}", starts_at: from, ends_at: to)
      end
    end

    def last90
      Cycle.new(key: "last90", label: "Last 90 days", starts_at: 90.days.ago, ends_at: nil)
    end

    def current = named.first

    def find(key) = all.find { |c| c.key == key.to_s }

    def for_time(time)
      named.find { |c| time >= c.starts_at && (c.ends_at.nil? || time < c.ends_at) }
    end
  end
end
