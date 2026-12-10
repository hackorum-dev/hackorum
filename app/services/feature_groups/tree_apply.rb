module FeatureGroups
  module TreeApply
    ACTIONS = %w[parent merge_into create].freeze
    QUIET = %i[applied unchanged created promoted].freeze
    REQUIRED = {
      "areas" => %w[name summary category],
      "groups" => %w[name action target],
      "threads" => %w[topic_id before node rationale]
    }.freeze

    module_function

    def apply!(doc)
      kind = doc["kind"]
      raise ArgumentError, "unknown kind #{kind.inspect}" unless REQUIRED.key?(kind)

      entries = doc["entries"]
      raise ArgumentError, "entries must be a list" unless entries.is_a?(Array)

      entries.each { |entry| check!(kind, entry) }
      refresh = []
      entries.each_with_object(Hash.new(0)) do |entry, counts|
        outcome = send("apply_#{kind.singularize}!", entry, refresh)
        counts[outcome] += 1
        yield outcome, label(kind, entry) if block_given? && !QUIET.include?(outcome)
      end
    ensure
      FeatureGroups::Versions.refresh_isolated!(refresh.uniq) if refresh.present?
    end

    def label(kind, entry)
      kind == "threads" ? "topic #{entry['topic_id']}" : entry["name"]
    end

    def check!(kind, entry)
      ok = entry.is_a?(Hash) && REQUIRED[kind].all? { |key| entry.key?(key) }
      ok &&= entry["category"].present? if kind == "areas"
      raise ArgumentError, "bad #{kind} entry: #{entry.inspect}" unless ok
      return unless kind == "groups" && !ACTIONS.include?(entry["action"])

      raise ArgumentError, "unknown action #{entry['action'].inspect} for #{entry['name']}"
    end

    def find(name)
      FeatureGroup.find_by_normalized_name(name) if name.present?
    end

    def same?(a, b)
      FeatureGroup.normalize_name(a) == FeatureGroup.normalize_name(b)
    end

    def apply_area!(entry, _refresh)
      FeatureGroup.transaction do
        category = find(entry["category"])
        return :conflict if category && !category.category?

        existing = find(entry["name"])
        return place_area!(existing, category, entry) if existing&.area?

        source = find(entry["promote"])
        return :stale if source && !same?(source.name, entry["promote"])
        return place_area!(source, category, entry) if source&.area?
        return :conflict if existing && existing != source
        return :conflict if source&.children&.live&.exists?
        return :human if source&.source == "human"

        category ||= create_category!(entry)
        if source
          source.update!(area: true, parent: category, name: entry["name"], summary: entry["summary"])
          :promoted
        else
          FeatureGroup.create!(name: entry["name"], summary: entry["summary"], source: "seed", area: true, parent: category)
          :created
        end
      end
    rescue ActiveRecord::RecordInvalid
      :conflict
    end

    def place_area!(area, category, entry)
      return :unchanged if category && area.parent_id == category.id
      return :human if area.source == "human"

      area.update!(parent: category || create_category!(entry))
      :applied
    end

    def create_category!(entry)
      FeatureGroup.create!(name: entry["category"], source: "seed", category: true)
    end

    def apply_group!(entry, refresh)
      FeatureGroup.transaction do
        group = find(entry["name"]) || find(entry["rename"])
        target = find(entry["target"])
        names = [ entry["name"], entry["rename"] ].compact
        return :stale if group && group != target && names.none? { |n| same?(group.name, n) }
        return :conflict if group&.category? || target&.category?

        case entry["action"]
        when "create" then create_group!(entry, group, target)
        when "parent" then parent_group!(entry, group, target)
        else merge_group!(group, target, refresh)
        end
      end
    rescue ActiveRecord::RecordInvalid, ArgumentError
      :conflict
    end

    def create_group!(entry, group, target)
      return :missing unless target
      return :conflict unless target.area?
      return (group.parent_id == target.id ? :unchanged : :conflict) if group

      FeatureGroup.create!(name: entry["name"], summary: entry["summary"], source: "llm", parent: target)
      :applied
    end

    def parent_group!(entry, group, target)
      return :missing unless group && target
      return :conflict unless target.area?

      attrs = { parent_id: target.id }
      attrs[:name] = entry["rename"] if entry["rename"].present?
      attrs[:summary] = entry["summary"] if entry["summary"].present?
      group.assign_attributes(attrs)
      return :unchanged unless group.changed?
      return :human if group.source == "human"

      group.save!
      :applied
    end

    def merge_group!(group, target, refresh)
      return :missing unless group && target
      return :unchanged if group == target
      return :seed if group.source == "seed"
      return :human if group.source == "human"

      group.merge_into!(target)
      refresh.push(group.id, target.id)
      :applied
    end

    def apply_thread!(entry, refresh)
      FeatureGroup.transaction do
        topic = Topic.find_by(id: entry["topic_id"])
        node = find(entry["node"])
        next :missing unless topic && node
        next :conflict if node.category?

        membership = FeatureGroupTopic.lock.find_by(topic_id: topic.id)
        next :human if membership&.human? || ClassificationState.human.exists?(topic_id: topic.id)

        current = membership&.feature_group&.surviving
        next :unchanged if current == node
        next :stale unless same?(current&.name, entry["before"])

        membership ||= FeatureGroupTopic.new(topic_id: topic.id)
        membership.update!(feature_group_id: node.id, source: "llm", classification_run_id: nil)
        Wiki::Log.record!(domain: "classification", topic_id: topic.id, kind: "tree_apply",
                          diff: { "feature_group_id" => [ current&.id, node.id ] }, endorses: false)
        refresh.concat([ current&.id, node.id ].compact)
        :applied
      end
    end
  end
end
