module Triage
  class Publisher
    def self.call(run, tags: nil, text: nil)
      new(run, tags:, text:).call
    end

    def initialize(run, tags: nil, text: nil)
      @run = run
      @tags = tags
      @text = text
    end

    def call
      return unless @run.status == "done" && @run.published? && @run == TriageRun.current(@run.topic_id)
      return if Triage::Holds.active(@run.topic_id)

      WebDatabaseBudget.authorized do
        write_note
        link_commits
      end
    end

    private

    def write_note
      Triage::BotNote.new(@run.topic).write!(tags: @tags || Triage::Ingestor.tags_for(@run), text: note_text)
    end

    def note_text
      text = @text.presence || @run.result["summary"].to_s
      return text unless @run.verdict == "multi_report"

      ([ text ] + @run.result["findings"].map { |f| "- #{f}" }).join("\n")
    end

    def link_commits
      fixes = @run.commits.where(role: "fix", found_by: "bisect").where.not(commit_id: nil).includes(:commit).map(&:commit)
      originals = Commit.where(sha: fixes.filter_map(&:cherry_picked_from_sha))
      wanted = (fixes + originals).map(&:id).uniq
      wanted -= TriageDismissal.where(topic_id: @run.topic_id, commit_id: wanted).pluck(:commit_id)
      return if wanted.empty?

      rows = CommitTopic.where(topic_id: @run.topic_id, commit_id: wanted).index_by(&:commit_id)
      changed = []
      wanted.each do |id|
        row = rows[id]
        if row.nil?
          CommitTopic.create!(commit_id: id, topic_id: @run.topic_id, source: "triage", confidence: 1.0)
          changed << id
        elsif row.source == "llm"
          row.update!(source: "triage", confidence: 1.0)
          changed << id
        end
      end
      return if changed.empty?

      Topic.refresh_commit_aggregates!([ @run.topic_id ])
      TopicLinks.sync_commits!(changed)
      TopicLinks.sync_fixes!(changed)
    end
  end
end
