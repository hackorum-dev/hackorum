module Bugs
  class Filter
    KEYS = %w[verdict impact effect version group review llm_differs not_a_bug evidence relation all thread closure step waiting reported fixed].freeze
    MULTI = %w[verdict impact effect version review closure step waiting].freeze
    SIDEBAR = %w[review thread verdict impact effect closure step waiting version group].freeze

    THREAD = {
      "replies" => "COALESCE(bt.has_replies, FALSE)",
      "no_replies" => "NOT COALESCE(bt.has_replies, FALSE)",
      "patch" => "COALESCE(bt.has_patch, FALSE)",
      "no_patch" => "NOT COALESCE(bt.has_patch, FALSE)",
      "commitfest" => "COALESCE(bt.in_commitfest, FALSE)"
    }.freeze

    def initialize(params)
      @values = KEYS.each_with_object({}) do |key, out|
        raw = params.respond_to?(:[]) ? params[key] : nil
        raw = params[key.to_sym] if raw.nil? && params.is_a?(Hash)
        value = MULTI.include?(key) ? normalize_many(key, raw) : normalize(key, raw)
        out[key] = value if value
      end
    end

    def to_h
      @values.dup
    end

    def with(changes)
      merged = @values.merge(changes.to_h.stringify_keys)
      merged.compact
    end

    def selected?(key, value)
      Array(@values[key]).include?(value)
    end

    def apply(scope)
      @values.reduce(scope) { |rel, (key, value)| send(:"apply_#{key}", rel, value) }
    end

    private

    def normalize_many(key, raw)
      raw = [ raw ] if raw.is_a?(String)
      return nil unless raw.is_a?(Array)

      list = raw.filter_map { |v| normalize(key, v) }.uniq
      list.size > 1 ? list : list.first
    end

    def normalize(key, raw)
      return nil unless raw.is_a?(String)

      case key
      when "verdict" then raw if BugState::VERDICTS.include?(raw)
      when "impact" then raw if raw == "none" || BugState::IMPACTS.include?(raw)
      when "effect" then raw if BugState::EFFECTS.include?(raw)
      when "version" then raw if Values::VERSION.match?(raw)
      when "group" then raw if raw == "none" || raw.match?(/\A[\w-]{1,200}\z/)
      when "review" then raw if BugState::REVIEW_STATES.include?(raw)
      when "llm_differs" then "1" if %w[1 yes true].include?(raw)
      when "evidence" then raw if TriageLink::EVIDENCE.include?(raw)
      when "relation" then raw if TriageLink::RELATIONS.include?(raw)
      when "all" then "1" if raw == "1"
      when "not_a_bug" then raw if Dashboard::NOT_A_BUG.key?(raw.to_sym)
      when "thread" then raw if THREAD.key?(raw)
      when "closure" then raw if Closure::STATES.include?(raw)
      when "step" then raw if Closure::STEPS.include?(raw)
      when "waiting" then raw if Dashboard::WAITING.key?(raw)
      when "reported", "fixed" then raw if FeatureStats::Cycles.find(raw)
      end
    end

    def apply_verdict(rel, value) = rel.where(verdict: value)
    def apply_impact(rel, value) = rel.where(impact: Array(value).map { |v| v == "none" ? nil : v })
    def apply_effect(rel, value) = rel.where(effect: value)
    def apply_version(rel, value) = rel.where("bug_states.affected_versions && ARRAY[?]::varchar[]", Array(value))
    def apply_review(rel, value) = rel.merge(Array(value).map { |v| BugState.review_state(v) }.reduce(:or))
    def apply_llm_differs(rel, _value) = rel.where(llm_differs: true)
    def apply_all(rel, _value) = rel
    def apply_not_a_bug(rel, value) = Dashboard::NOT_A_BUG.fetch(value.to_sym).call(rel)

    def apply_thread(rel, value) = facts(rel, THREAD.fetch(value))
    def apply_closure(rel, value) = facts(rel, "(#{Closure.state_sql}) IN (?)", Array(value))
    def apply_step(rel, value) = facts(rel, "(#{Closure.step_sql}) IN (?)", Array(value))
    def apply_waiting(rel, value) = facts(rel, "#{Dashboard.open_sql} AND (#{Dashboard.waiting_sql}) IN (?)", Array(value))

    def apply_evidence(rel, value) = linked(rel, evidence: value)
    def apply_relation(rel, value) = linked(rel, relation: value)

    def apply_reported(rel, value) = in_cycle(rel, :reported_at, value)
    def apply_fixed(rel, value) = in_cycle(rel, :fixed_at, value)

    def in_cycle(rel, column, key)
      cycle = FeatureStats::Cycles.find(key) or return rel.none
      range = cycle.ends_at ? (cycle.starts_at...cycle.ends_at) : (cycle.starts_at..)
      rel.where(topic_id: BugThread.where(column => range).select(:topic_id))
    end

    def apply_group(rel, value)
      if value == "none"
        rel.where.not(topic_id: Dashboard::GROUPED_TOPICS)
      else
        ids = FeatureGroup.find_by(slug: value)&.surviving&.subtree_ids.to_a
        rel.where(topic_id: FeatureGroupTopic.joins(:feature_group)
          .joins("JOIN feature_groups eg ON eg.id = COALESCE(feature_groups.merged_into_id, feature_groups.id)")
          .where("eg.id IN (?)", ids.presence || [ 0 ]).select(:topic_id))
      end
    end

    def facts(rel, *condition)
      rel.where(id: Closure.join(BugState.all).where(*condition).select(:id))
    end

    def linked(rel, **attrs)
      topics = rel.select(:topic_id)
      links = TriageLink.where(**attrs, topic_id: topics, other_topic_id: topics)
      rel.where("bug_states.topic_id IN (?) OR bug_states.topic_id IN (?)", links.select(:topic_id), links.select(:other_topic_id))
    end
  end
end
