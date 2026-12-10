module Wiki
  module States
    module_function

    def for(domain, topic_id: nil, feature_group_id: nil)
      case domain
      when "bug" then BugState.find_by(topic_id: topic_id)
      when "classification" then ClassificationState.find_by(topic_id: topic_id)
      when "tree" then FeatureGroup.find_by(id: feature_group_id)
      else raise ArgumentError, "unknown domain #{domain}"
      end
    end
  end
end
