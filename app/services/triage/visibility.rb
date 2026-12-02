module Triage
  class Visibility
    PUBLIC_FILE_NAMES = %w[test.json test.patch debug.patch custom_builds.json].freeze
    AGENT_LOGS = Triage::Processor::Uploads::AGENT_LOGS
    TEST_FILE_NAMES = Triage::TopicMerge::TEST_FILES

    attr_reader :topic, :user

    def initialize(topic, user)
      @topic = topic
      @user = user
      @test_sources = {}
    end

    def admin?
      user&.admin? ? true : false
    end

    def page_run(run_id = nil)
      return admin? ? TriageRun.current(topic.id) : TriageRun.public_current(topic.id) if run_id.nil? || run_id == ""

      id = run_id.to_s[/\A\d+\z/]
      id && page_runs.find_by(id:)
    end

    def files_withheld?(run)
      !admin? && held?(run.topic_id)
    end

    def test_source(run)
      return @test_sources[run.id] if @test_sources.key?(run.id)

      @test_sources[run.id] = run.files.exists?(name: "test.patch") ? run : owner_test_run(run.test_topic_id)
    end

    def test_withheld?(run)
      source = test_source(run)
      !admin? && source.present? && (held?(source.topic_id) || !source.published?)
    end

    def file_visible?(file)
      return false unless file && name_visible?(file.name)

      run = file.triage_run
      return reused_test_visible?(file) unless run.topic_id == topic.id

      admin? || (run.published? && !files_withheld?(run))
    end

    def link_visible?(link, published_topic_ids: nil)
      return false unless [ link.topic_id, link.other_topic_id ].include?(topic.id)

      other = link.other(topic.id)
      return true if admin?

      (link.triage_run_id.nil? || link.triage_run&.published?) && !held?(topic.id) && !held?(other) &&
        (published_topic_ids ? published_topic_ids.include?(other) : TriageRun.published.exists?(topic_id: other))
    end

    def related_visible?(topic_id)
      related = Topic.find_by(id: topic_id)&.final_topic
      related.present? && (admin? || !held?(related.id))
    end

    private

    def name_visible?(name)
      admin? || PUBLIC_FILE_NAMES.include?(name) || (name.match?(Triage::Ingestor::LOG_NAME) && AGENT_LOGS.exclude?(name))
    end

    def held?(topic_id)
      @held ||= TriageHold.active.distinct.pluck(:topic_id).to_set
      @held.include?(topic_id)
    end

    def page_runs
      (admin? ? TriageRun.done : TriageRun.published).where(topic_id: topic.id)
    end

    def reuser_runs
      (admin? ? TriageRun.all : TriageRun.published).where(topic_id: topic.id)
    end

    def with_test_patch
      TriageFile.where(name: "test.patch").select(:triage_run_id)
    end

    def owner_test_run(owner_id)
      return nil unless owner_id

      TriageRun.done.where(topic_id: owner_id, id: with_test_patch).order(created_at: :desc, id: :desc).first
    end

    # another thread's test is served here only through a run of this thread that reuses it
    def reused_test_visible?(file)
      return false unless TEST_FILE_NAMES.include?(file.name)

      source = file.triage_run
      reuser = reuser_runs.where(test_topic_id: source.topic_id).where.not(id: with_test_patch).first
      reuser.present? && test_source(reuser) == source && !files_withheld?(reuser) && !test_withheld?(reuser)
    end
  end
end
