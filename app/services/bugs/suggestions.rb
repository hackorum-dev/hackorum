module Bugs
  module Suggestions
    module_function

    def for(topic, visibility)
      result = BugState.find_by(topic_id: topic.id)&.triage_run&.result
      return [] unless result.is_a?(Hash)

      entries = entries(result)
      topics = Topic.where(id: entries.map { |e| e[:topic_id] }).index_by(&:id)
      entries = entries.filter_map do |e|
        final = topics[e[:topic_id]]&.final_topic
        final && final.id != topic.id ? e.merge(topic: final) : nil
      end
      ids = entries.map { |e| e[:topic].id }
      usable = BugState.where(topic_id: ids).pluck(:topic_id).to_set - taken(topic.id, ids)

      entries.select { |e| usable.include?(e[:topic].id) && visibility.visible?(e[:topic].id) }
             .uniq { |e| e[:topic].id }
             .map { |e| e.slice(:topic, :relation, :evidence) }
    end

    def entries(result)
      related = list(result["related"]).map { |e| { topic_id: e["topic_id"], relation: e["relation"].to_s, evidence: e["evidence"].to_s } }
      same = list(result["same_as"]).map { |e| { topic_id: e["topic_id"], relation: "same bug", evidence: (e["reason"] || e["evidence"]).to_s } }
      (related + same).select { |e| e[:topic_id].is_a?(Integer) }
    end
    private_class_method :entries

    def list(value)
      Array(value).grep(Hash)
    end
    private_class_method :list

    def taken(topic_id, ids)
      linked = TriageLink.for_topic(topic_id).pluck(:topic_id, :other_topic_id).flatten
      dismissed = TriageDismissal.where(topic_id: topic_id, other_topic_id: ids)
                                 .or(TriageDismissal.where(topic_id: ids, other_topic_id: topic_id))
                                 .pluck(:topic_id, :other_topic_id).flatten
      (linked + dismissed).to_set
    end
    private_class_method :taken
  end
end
