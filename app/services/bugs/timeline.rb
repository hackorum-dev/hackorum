module Bugs
  class Timeline
    def initialize(visibility)
      @visibility = visibility
    end

    def monthly
      reported = Hash.new(0)
      closed = Hash.new(0)
      rows.each do |r|
        reported[r[:reported]] += r[:n]
        closed[r[:closed]] += r[:n] if r[:closed]
      end
      {
        categories: categories,
        reported: categories.map { |m| reported[m] },
        closed: categories.map { |m| closed[m] },
        open: categories.map { |m| m == categories.last }
      }
    end

    def cumulative
      series = categories.map do |m|
        reported = closed = likely = 0
        rows.each do |r|
          next if r[:reported] > m

          reported += r[:n]
          if r[:closed] && r[:closed] <= m
            closed += r[:n]
          elsif r[:state] == "closed" || r[:state] == "likely_closed"
            likely += r[:n]
          end
        end
        [ closed, likely, reported - closed - likely ]
      end
      closed, likely, open = series.transpose.presence || [ [], [], [] ]
      totals = { reported: rows.sum { |r| r[:n] }, closed: 0, likely_closed: 0, open: 0 }
      rows.each { |r| totals[r[:state] == "fixed" ? :closed : r[:state].to_sym] += r[:n] }
      { categories: categories, closed: closed, likely_closed: likely, open: open, totals: totals }
    end

    def time_to_fix
      rel = BugThread.from("bug_threads bt").where("bt.reported_at >= ? AND bt.fixed_at IS NOT NULL", Bugs::SINCE)
      rel = rel.where("bt.topic_id NOT IN (?)", TriageHold.active.select(:topic_id)) unless @visibility.admin?
      counts = rel.group(Arel.sql(Dashboard.fix_time_sql)).count
      Dashboard::FIX.keys.map { |k| [ k, counts[k].to_i ] }
    end

    private

    def categories
      @categories ||= begin
        last = Time.current.to_date.beginning_of_month
        months = []
        m = Bugs::SINCE.beginning_of_month
        while m <= last
          months << m.strftime("%Y-%m")
          m = m.next_month
        end
        months
      end
    end

    def rows
      @rows ||= begin
        inner = BugThread.from("bug_threads bt")
          .joins("LEFT JOIN bug_states ON bug_states.topic_id = bt.topic_id")
          .where("bt.reported_at >= ?", Bugs::SINCE)
          .select(Arel.sql(<<~SQL.squish))
            bt.reported_at, #{Closure.state_sql} AS state,
            CASE #{Closure.state_sql}
              WHEN 'fixed' THEN bt.fixed_at
              WHEN 'closed' THEN COALESCE(#{Closure.confirmed_at_sql}, bug_states.edited_at, bt.reported_at)
            END AS closed_at
          SQL
        inner = inner.where("bt.topic_id NOT IN (?)", TriageHold.active.select(:topic_id)) unless @visibility.admin?
        sql = ApplicationRecord.sanitize_sql_array([ <<~SQL.squish, { now: Time.current } ])
          SELECT state, to_char(reported_at, 'YYYY-MM') AS reported,
                 CASE WHEN closed_at IS NOT NULL
                   THEN to_char(LEAST(GREATEST(closed_at, reported_at), :now), 'YYYY-MM') END AS closed,
                 COUNT(*) AS n
          FROM (#{inner.to_sql}) t
          GROUP BY 1, 2, 3
        SQL
        BugThread.connection.select_all(sql).map do |r|
          { state: r["state"], reported: r["reported"], closed: r["closed"], n: r["n"].to_i }
        end
      end
    end
  end
end
