module Triage
  class Page
    PROSE = {
      repro_how: %w[repro how],
      repro_reason: %w[repro reason],
      effect: %w[impact effect],
      reach: %w[impact reach],
      production_effect: %w[impact production_effect],
      rationale: %w[impact rationale],
      hardening_reason: %w[hardening reason],
      fix_evidence: %w[fix evidence],
      introduced_evidence: %w[introduced_by evidence],
      summary: %w[summary]
    }.freeze
    EVIDENCE_ORDER = TriageLink::EVIDENCE
    NUMERIC_VERSION = /\A\d+(\.\d+)*\z/

    attr_reader :topic, :run, :visibility

    def initialize(topic, run, visibility)
      @topic = topic
      @run = run
      @visibility = visibility
    end

    def header
      { date: run.finished_at || run.created_at, model: run.model, effort: run.effort, run_id: run.id, tags: Triage::Ingestor.tags_for(run) }
    end

    def matrix
      return nil if checks.empty?

      cells = checks.index_by { |c| [ c.version, c.flavor ] }
      versions = checks.map(&:version).uniq.sort_by { |v| version_key(v) }
      flavors = checks.map(&:flavor).uniq.sort_by { |f| [ %w[debug release].index(f) || 2, f.to_s ] }
      { versions: versions, flavors: flavors, cells: cells }
    end

    def checked
      at = checks.filter_map(&:checked_at).max
      return nil unless at

      { at: at, master_sha: checks.find { |c| c.version == "master" }&.sha }
    end

    def commits
      run.commits.includes(:commit).order(:id).sort_by { |c| [ c.role == "fix" ? 0 : 1, c.id ] }.map do |c|
        { role: c.role, sha: c.sha, version: c.version, found_by: c.found_by, commit: c.commit }
      end
    end

    def files
      @files ||= visible_files
    end

    def files_note
      return admin_files_note if visibility.admin?

      "Files are not available at the moment." if visibility.files_withheld?(run) || (reused_source && visibility.test_withheld?(run))
    end

    def links
      all = TriageLink.for_topic(topic.id).includes(:topic, :other_topic, :triage_run).to_a
      published = TriageRun.published.where(topic_id: all.map { |l| l.other(topic.id) }).distinct.pluck(:topic_id).to_set unless visibility.admin?
      all.select { |l| visibility.link_visible?(l, published_topic_ids: published) }
        .sort_by { |l| [ EVIDENCE_ORDER.index(l.evidence) || EVIDENCE_ORDER.size, l.id ] }
        .map { |l| { topic: l.topic_id == topic.id ? l.other_topic : l.topic, evidence: l.evidence, source: l.source, details: l.details } }
    end

    def related
      list(result["related"]).filter_map do |entry|
        next unless entry.is_a?(Hash) && visibility.related_visible?(entry["topic_id"])

        related = Topic.find_by(id: entry["topic_id"])&.final_topic
        { topic: related, relation: entry["relation"], evidence: entry["evidence"] }
      end
    end

    def custom_builds
      file = run.files.find_by(name: "custom_builds.json")
      return nil unless file && visibility.file_visible?(file)

      parsed = JSON.parse(file.body.to_s.dup.force_encoding(Encoding::UTF_8))
      parsed.is_a?(Array) ? parsed.grep(Hash) : nil
    rescue JSON::ParserError, EncodingError
      nil
    end

    def earlier_runs
      scope = TriageRun.without_result.where(topic_id: topic.id).where.not(id: run.id)
      scope = scope.published unless visibility.admin?
      scope.order(created_at: :desc, id: :desc).to_a
    end

    def prose
      texts = PROSE.transform_values { |path| text(dig(result, path)) }
      texts.merge(findings: list(result["findings"]).select { |f| f.is_a?(String) })
    end

    private

    def admin_files_note
      if TriageHold.active.exists?(topic_id: run.topic_id)
        "Files withheld: the thread has an active hold."
      elsif reused_source && (TriageHold.active.exists?(topic_id: reused_source.topic_id) || !reused_source.published?)
        "Test withheld: the test's thread has an active hold or its run is not public."
      end
    end

    def result
      run.result.is_a?(Hash) ? run.result : {}
    end

    def dig(data, path)
      path.reduce(data) { |node, key| node.is_a?(Hash) ? node[key] : (return nil) }
    end

    def text(value)
      value.is_a?(String) && value.present? ? value : nil
    end

    def list(value)
      value.is_a?(Array) ? value : []
    end

    def checks
      @checks ||= run.checks.order(:checked_at, :id).to_a
    end

    def version_key(version)
      if version.match?(NUMERIC_VERSION)
        [ 0, version.split(".").map(&:to_i), "" ]
      else
        [ version == "master" ? 2 : 1, [], version ]
      end
    end

    def reused_source
      source = visibility.test_source(run)
      source if source && source != run
    end

    def listed(scope)
      scope.select(:id, :triage_run_id, :name, :kind, :byte_size, :created_at).order(:name)
    end

    def visible_files
      own = listed(run.files).map { |f| { file: f, owner_topic: topic } }
      reused = reused_source ? listed(reused_source.files.where(name: Visibility::TEST_FILE_NAMES)).map { |f| { file: f, owner_topic: reused_source.topic } } : []
      (own + reused).select { |entry| visibility.file_visible?(entry[:file]) }
    end
  end
end
