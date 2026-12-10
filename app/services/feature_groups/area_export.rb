module FeatureGroups
  module AreaExport
    OPENING_CHARS = 1500
    HINTS = 3

    module_function

    def rows(since:)
      Enumerator.new do |y|
        scope(since).find_each { |state| y << row(state) }
      end
    end

    def scope(since)
      ClassificationState.where(human: false).joins(:topic).includes(:topic)
        .where("topics.last_message_at >= ?", since)
        .where.not(topic_id: with_area)
    end

    def with_area
      FeatureGroupTopic.joins(:feature_group)
        .joins("LEFT JOIN feature_groups parents ON parents.id = feature_groups.parent_id")
        .where("feature_groups.area OR parents.area")
        .select(:topic_id)
    end

    def row(state)
      topic = state.topic
      first = topic.messages.order(:created_at, :id).first
      {
        topic_id: topic.id,
        title: topic.title,
        kind: state.kind,
        size: state.size,
        feature_name: feature_name(topic),
        first_message: MessageBodyText.strip_quotes(first&.body).strip[0, OPENING_CHARS],
        file_hint: file_hint(topic),
        before: FeatureGroupTopic.find_by(topic_id: topic.id)&.feature_group&.surviving&.name
      }
    end

    def feature_name(topic)
      ClassificationRun.done.where(topic_id: topic.id).order(:created_at, :id).last&.result&.dig("feature_name")
    end

    def file_hint(topic)
      paths = CommitFile.where(commit_id: CommitTopic.where(topic_id: topic.id).select(:commit_id)).pluck(:path) +
              PatchSubmissionFile.where(message_id: topic.messages.select(:id)).pluck(:path)
      paths.filter_map { |path| dir(path) }.tally.sort_by { |d, n| [ -n, d ] }.first(HINTS).map(&:first)
    end

    def dir(path)
      parts = path.split("/")[0..-2]
      return if parts.empty?

      parts.first(parts.first == "src" ? 3 : 2).join("/")
    end
  end
end
