module Bugs
  class Dashboard
    WAITING = { "1m" => "1 month", "3m" => "3 months", "1y" => "1 year", "2y" => "2 years", "older" => nil }.freeze
    FIX = { "before" => "0", "1w" => "1 week", "1m" => "1 month", "3m" => "3 months", "1y" => "1 year", "older" => nil }.freeze

    WAITING_LABELS = {
      "1m" => "under 1 month", "3m" => "1-3 months", "1y" => "3-12 months", "2y" => "1-2 years", "older" => "over 2 years"
    }.freeze
    FIX_LABELS = {
      "before" => "fix before the report", "1w" => "under 1 week", "1m" => "1 week-1 month",
      "3m" => "1-3 months", "1y" => "3-12 months", "older" => "over 1 year"
    }.freeze

    OPEN_STEPS = (Closure::STEPS - [ "fixed" ]).freeze

    NOT_A_BUG = {
      llm: ->(s) { s.llm_not_a_bug },
      human: ->(s) { s.human_not_a_bug },
      llm_only: ->(s) { s.llm_not_a_bug.where(human: true).where.not(verdict: "likely_not_a_bug") },
      human_only: ->(s) { s.human_not_a_bug.where.not(id: BugState.llm_not_a_bug.select(:id)) }
    }.freeze

    GROUPED_TOPICS = FeatureGroupTopic.with_area.select(:topic_id)

    REPORTED_AT = "COALESCE(bt.reported_at, (SELECT t.created_at FROM topics t WHERE t.id = bug_states.topic_id))".freeze

    def self.open_sql = "(#{Closure.state_sql}) = 'open'"

    def self.waiting_sql(now = Time.current)
      whens = WAITING.filter_map do |key, span|
        next unless span

        ActiveRecord::Base.sanitize_sql_array([ "WHEN #{REPORTED_AT} > ?::timestamp - interval '#{span}' THEN ?", now, key ])
      end
      "CASE #{whens.join(' ')} ELSE 'older' END"
    end

    def self.fix_time_sql
      whens = FIX.filter_map do |key, span|
        next unless span

        ActiveRecord::Base.sanitize_sql_array([ "WHEN bt.fixed_at < bt.reported_at + interval '#{span}' THEN ?", key ])
      end
      "CASE #{whens.join(' ')} ELSE 'older' END"
    end

    def initialize(scope)
      @scope = Closure.join(scope.reorder(nil).unscope(:limit, :offset))
    end

    def total
      @scope.count
    end

    def funnel
      step = Closure.step_sql
      row = confirmed.pick(*[
        "TRUE",
        "(#{step}) <> 'no_reply'",
        "(#{step}) IN ('fixed', 'commitfest', 'patch')",
        "(#{step}) IN ('fixed', 'commitfest')",
        "(#{Closure.state_sql}) = 'fixed'",
        "#{self.class.open_sql} AND (#{step}) = 'no_reply'"
      ].map { |c| Arel.sql("COUNT(*) FILTER (WHERE #{c})") })
      %i[confirmed replied patch commitfest committed open_no_reply].zip(row || [ 0 ] * 6).to_h
    end

    def open_by_impact
      impacts = BugState::IMPACTS.to_h { |i| [ i, i ] }
      impacts["none"] = nil if open_counts.any? { |(impact, _), n| impact.nil? && n.positive? }
      impacts.transform_values do |impact|
        OPEN_STEPS.to_h { |s| [ s, open_counts[[ impact, s ]].to_i ] }
      end
    end

    def open_step_totals
      OPEN_STEPS.to_h { |s| [ s, open_counts.sum { |(_, step), n| step == s ? n : 0 } ] }
    end

    def waiting
      counts = open_confirmed.group(Arel.sql(self.class.waiting_sql)).count
      WAITING.keys.map { |k| [ k, counts[k].to_i ] }
    end

    def versions(all: false)
      rel = all ? @scope : open_confirmed
      counts = rel.joins("CROSS JOIN LATERAL unnest(bug_states.affected_versions) AS v(version)").group("v.version").count
      Values.sort_versions(counts.keys).map { |v| [ v, counts[v] ] }
    end

    def checked
      row = @scope.pick(*[
        "NOT bug_states.human", "bug_states.human AND bug_states.endorsement_count = 0",
        "bug_states.human AND bug_states.endorsement_count = 1", "bug_states.endorsement_count >= 2", "bug_states.llm_differs"
      ].map { |c| Arel.sql("COUNT(*) FILTER (WHERE #{c})") })
      %i[llm_only stale once two_plus llm_differs].zip(row || [ 0 ] * 5).to_h
    end

    def verdicts
      counts = @scope.group(:verdict)
        .pluck(:verdict, Arel.sql("COUNT(*)"), Arel.sql("COUNT(*) FILTER (WHERE bug_states.human AND bug_states.endorsement_count >= 1)"))
        .to_h { |v, total, checked| [ v, [ total, checked ] ] }
      BugState::VERDICTS.to_h { |v| [ v, counts.fetch(v, [ 0, 0 ]) ] }
    end

    def effects
      counts = confirmed.where.not(effect: nil).group(:effect).count
      BugState::EFFECTS.to_h { |v| [ v, counts[v].to_i ] }
    end

    def groups = rollup(FeatureGroup.area_id_sql("eg"))

    def categories
      rollup(FeatureGroup.category_id_sql("ag"), "LEFT JOIN feature_groups ag ON ag.id = #{FeatureGroup.area_id_sql('eg')}")
    end

    def not_a_bug
      NOT_A_BUG.transform_values { |f| f.call(@scope).count }
    end

    def clusters
      topics = @scope.select(:topic_id)
      join_pairs(TriageLink.where(relation: "same_bug", topic_id: topics, other_topic_id: topics).pluck(:topic_id, :other_topic_id))
    end

    private

    def rollup(key_sql, extra_join = nil)
      rel = @scope
        .joins("LEFT JOIN feature_group_topics fgt ON fgt.topic_id = bug_states.topic_id")
        .joins("LEFT JOIN feature_groups fg ON fg.id = fgt.feature_group_id")
        .joins("LEFT JOIN feature_groups eg ON eg.id = COALESCE(fg.merged_into_id, fg.id)")
      rel = rel.joins(extra_join) if extra_join
      counts = rel.group(Arel.sql(key_sql)).count
      records = FeatureGroup.where(id: counts.keys.compact).index_by(&:id)
      counts.map { |id, n| [ records[id], n ] }.sort_by { |g, n| [ g ? 0 : 1, -n, g&.name.to_s ] }
    end

    def confirmed
      @scope.where(verdict: "confirmed_bug")
    end

    def open_confirmed
      confirmed.where(self.class.open_sql)
    end

    def open_counts
      @open_counts ||= open_confirmed.group(:impact, Arel.sql(Closure.step_sql)).count
    end

    def join_pairs(pairs)
      parent = Hash.new { |h, k| h[k] = k }
      find = ->(x) { x = parent[x] until parent[x] == x; x }
      pairs.each { |a, b| parent[find.(a)] = find.(b) }
      parent.keys.group_by { |t| find.(t) }.values
        .select { |c| c.size >= 2 }.map(&:sort).sort_by { |c| [ -c.size, c.first ] }
    end
  end
end
