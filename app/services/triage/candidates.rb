module Triage
  class Candidates
    Candidate = Struct.new(:topic, :run, :score, :why)

    ERROR_LINE = /^\s*(?:psql:.*?)?(?:ERROR|FATAL|PANIC|TRAP):\s*(.{12,})$/
    IDENTIFIER = /\b[a-z][a-z0-9]*(?:_[a-z0-9]+)+\b/
    BUG_NUMBER = /BUG #(\d+)/
    MIN_PHRASE = 12
    MAX_PHRASE = 120
    MAX_PHRASES = 3
    MAX_IDENTIFIERS = 5
    MIN_IDENTIFIER = 8
    MIN_SIMILARITY = 0.35

    def self.error_phrases(body)
      MessageBodyText.strip_quotes(body).lines.filter_map { |line|
        text = line.chomp[ERROR_LINE, 1] or next
        piece = text.split(/"[^"]*"|\d+/).map(&:strip).max_by(&:length)
        piece[0, MAX_PHRASE] if piece && piece.length >= MIN_PHRASE
      }.uniq.first(MAX_PHRASES)
    end

    def self.identifiers(title, body)
      "#{title}\n#{MessageBodyText.strip_quotes(body)}".scan(IDENTIFIER)
        .select { |word| word.length >= MIN_IDENTIFIER }.uniq.first(MAX_IDENTIFIERS)
    end

    def initialize(topic, limit: 20)
      @topic = topic
      @limit = limit
    end

    def call
      scored = ranked
      return [] if scored.empty?

      topics = Topic.where(id: scored.keys).index_by(&:id)
      runs = TriageRun.where(Links::CURRENT).where(topic_id: scored.keys).index_by(&:topic_id)
      scored.map { |id, (score, why)| Candidate.new(topics[id], runs[id], score, why) }
    end

    private

    def ranked
      merged = Hash.new { |hash, id| hash[id] = [ 0, [] ] }
      sources.each do |label, id, score|
        entry = merged[id]
        entry[0] += score
        entry[1] << label unless entry[1].include?(label)
      end
      merged.sort_by { |id, (score, _)| [ -score, -id ] }.first(@limit).to_h
    end

    def sources
      linked + bug_number + error_text + feature_group + similar_title + identifier
    end

    def eligible
      @eligible ||= Topic.active.where.not(id: @topic.id)
                         .where(id: TriageRun.where(Links::CURRENT).where("triage_runs.verdict <> 'multi_report'").select(:topic_id))
                         .where.not(id: TriageHold.active.select(:topic_id))
    end

    def first_body
      @first_body ||= Message.where(topic_id: @topic.id).order(:created_at, :id).limit(1).pick(:body).to_s
    end

    def linked
      ids = TopicLink.where(topic_id: @topic.id, other_topic_id: eligible.select(:id)).pluck(:other_topic_id) |
            TopicLink.where(other_topic_id: @topic.id, topic_id: eligible.select(:id)).pluck(:topic_id)
      ids.map { |id| [ "linked", id, 3 ] }
    end

    def bug_number
      number = @topic.title.to_s[BUG_NUMBER, 1] or return []
      eligible.where("topics.title ~ ?", "BUG ##{number}(\\D|$)").pluck(:id).map { |id| [ "same bug number", id, 3 ] }
    end

    def error_text
      self.class.error_phrases(first_body).flat_map do |phrase|
        topic_ids_matching("phraseto_tsquery('english', ?)", phrase).map { |id| [ "error text", id, 3 ] }
      end
    end

    def feature_group
      groups = FeatureGroupTopic.where(topic_id: @topic.id).joins(:feature_group).where(feature_groups: { area: false }).select(:feature_group_id)
      FeatureGroupTopic.where(feature_group_id: groups, topic_id: eligible.select(:id)).distinct.pluck(:topic_id)
                       .map { |id| [ "same feature", id, 1 ] }
    end

    def similar_title
      title = @topic.title.to_s
      similarity = Topic.sanitize_sql_array([ "similarity(topics.title, ?)", title ])
      eligible.where("similarity(topics.title, ?) >= ?", title, MIN_SIMILARITY).pluck(:id, Arel.sql(similarity))
              .map { |id, value| [ "similar title", id, (2 * value).round(2) ] }
    end

    def identifier
      self.class.identifiers(@topic.title, first_body).flat_map do |name|
        topic_ids_matching("plainto_tsquery('english', ?)", name).map { |id| [ "identifier #{name}", id, 1 ] }
      end
    end

    def topic_ids_matching(query, text)
      Message.where(topic_id: eligible.select(:id))
             .where("messages.body_tsv @@ #{query}", text).distinct.pluck(:topic_id)
    end
  end
end
