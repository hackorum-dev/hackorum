require "json"

module Triage
  class Ingestor
    Error = Class.new(StandardError)
    StorageError = Class.new(Error)

    SCHEMA = JSONSchemer.schema(Rails.root.join("config/triage/result.schema.json"))
    KINDS = {
      "test.json" => "manifest", "test.patch" => "test_patch", "debug.patch" => "debug_patch", "matrix.json" => "matrix",
      "points.json" => "proof", "bisect.json" => "proof", "custom_builds.json" => "builds"
    }.freeze
    OWN_TEST_FILES = %w[test.json test.patch matrix.json].freeze
    TEST_FILES = %w[test.json test.patch debug.patch matrix.json].freeze
    LOG_NAME = %r{\Alogs/[A-Za-z0-9_.-]+\.txt\z}
    CELL_KEY = %r{\A([A-Za-z0-9_.]+)/([a-z]+)\z}
    MAX_FILES = 40
    MAX_FILE_BYTES = 524_288
    MAX_LOG_BYTES = 200_000
    MAX_CELLS = 200
    MAX_STEPS = 200
    POINTS_KEYS = %w[commit parent commit_outcome parent_outcome proven version flavor].freeze
    BISECT_KEYS = %w[find first version flavor old new steps].freeze
    PROOF_FILES = %w[points.json bisect.json].freeze
    REPRO_TAG = { "reproduced" => "reproduced", "not_reproduced" => "not-reproduced",
                  "unclear" => "repro-unclear", "not_possible" => "repro-not-possible" }.freeze

    def self.upload_name?(name)
      KINDS.key?(name) || name.match?(LOG_NAME)
    end

    # the checks of a schema-valid result that the schema can not express
    def self.rule_errors(data)
      verdict = data["verdict"]
      multi = verdict == "multi_report"
      sec = data["security"].is_a?(Hash) ? data["security"] : {}
      errors = []
      errors << "impact needed exactly with confirmed_bug" unless data["impact"].nil? == (verdict != "confirmed_bug")
      errors << "repro must be null exactly with multi_report" unless data["repro"].nil? == multi
      errors << "findings must be present exactly with multi_report" unless Array(data["findings"]).any? == multi
      errors << "multi_report cannot have a test" if multi && data["test"]
      if sec["is_security"] && %w[attacker lacks gains].any? { |k| sec[k].blank? }
        errors << "security needs attacker, lacks and gains"
      end
      errors << "summary is blank" if data["summary"].to_s.strip.empty?
      fix = data["fix"].is_a?(Hash) ? data["fix"] : {}
      errors << "fix found needs a commit" if fix["status"] == "found" && Array(fix["commits"]).empty?
      errors
    end

    def self.tags_for(run)
      tags = [ REPRO_TAG[run.repro_status], run.verdict&.tr("_", "-") ]
      tags << "impact-#{run.impact}" if run.impact
      tags << "hardening" if run.hardening
      tags << "regression" if run.regression
      tags << "has-test" if run.has_test
      tags.compact
    end

    def initialize(run)
      @run = run
    end

    def call(result_path, files: {})
      plan = plan_uploads(files)
      data = parse_json(read_result(result_path), "result.json")
      validate!(data)
      reject_nul!(data, "result.json")
      @owner_id = resolve_test_owner(data)
      read_uploads(plan)
      validate_uploads!(data)
      parse_proofs!

      begin
        ActiveRecord::Base.transaction(requires_new: true) do
          attrs = store(data)
          links = Triage::Links.sync!(@run, result: data, test_topic_id: attrs[:test_topic_id])
          mechanical = Triage::Links.mechanical_to_held?(links) || Triage::Links.matches_held?(@run)
          held = Triage::Holds.decide!(@run, result: data, mechanical:)
          @run.finish!(status: "done", held:, **attrs)
          Triage::Publisher.call(@run)
          Bugs::Seed.from_run!(@run)
        end
      rescue ActiveRecord::ActiveRecordError => e
        @run.reload
        raise StorageError, "storing failed: #{e.message.lines.first}"
      end
      @run
    end

    private

    def read_result(path)
      raise Error, "result.json too large" if File.size(path) > MAX_FILE_BYTES

      File.binread(path).force_encoding(Encoding::UTF_8)
    rescue SystemCallError => e
      raise Error, "cannot read result.json: #{e.class}"
    end

    def reject_nul!(value, name)
      case value
      when String then raise Error, "#{name}: contains a NUL byte" if value.include?("\u0000")
      when Array then value.each { |v| reject_nul!(v, name) }
      when Hash then value.each { |k, v| [ k, v ].each { |x| reject_nul!(x, name) } }
      end
    end

    def parse_json(text, name)
      raise Error, "#{name}: not valid UTF-8" unless text.valid_encoding?

      JSON.parse(text)
    rescue JSON::ParserError => e
      raise Error, "invalid JSON in #{name}: #{e.message.lines.first}"
    end

    def validate!(data)
      errors = SCHEMA.validate(data).map { |e| e["error"] }
      raise Error, "schema: #{errors.first(3).join('; ')}" if errors.any?

      rules = self.class.rule_errors(data)
      raise Error, rules.first if rules.any?
    end

    def resolve_test_owner(data)
      id = data.dig("test", "reused_from")
      return nil unless id

      raise Error, "test cannot be reused from its own thread" if id == @run.topic_id

      named = reuse_source!(id)
      owner_id = named.test_topic_id || id
      return id if owner_id == id
      raise Error, "reused test: thread #{id} reuses the test of this thread" if owner_id == @run.topic_id

      owner = reuse_source!(owner_id)
      raise Error, "reused test: thread #{owner_id} reuses another test" if owner.test_topic_id

      owner_id
    end

    def reuse_source!(id)
      raise Error, "reused test: thread #{id} is not active" unless Topic.active.exists?(id)
      raise Error, "reused test: thread #{id} is held" if TriageHold.active.exists?(topic_id: id)

      source = TriageRun.current(id)
      raise Error, "reused test: thread #{id} has no test" unless source&.has_test
      raise Error, "reused test: thread #{id} has no test.patch" unless source.test_topic_id || source.files.exists?(name: "test.patch")

      source
    end

    def plan_uploads(files)
      raise Error, "too many files (max #{MAX_FILES})" if files.size > MAX_FILES

      files.to_h do |name, path|
        name = name.to_s
        kind = KINDS[name] || (name.match?(LOG_NAME) ? "log" : nil)
        raise Error, "unexpected file #{name.inspect}" unless kind

        size = File.size(path)
        raise Error, "#{name} too large" if kind != "log" && size > MAX_FILE_BYTES

        [ name, { kind:, path:, size: } ]
      rescue SystemCallError => e
        raise Error, "cannot read #{name}: #{e.class}"
      end
    end

    def read_uploads(plan)
      @uploads = plan.to_h do |name, up|
        [ name, { kind: up[:kind], body: read_body(name, up) } ]
      end
    end

    def read_body(name, up)
      File.open(up[:path], "rb") do |f|
        f.seek(up[:size] - MAX_LOG_BYTES) if up[:kind] == "log" && up[:size] > MAX_LOG_BYTES
        f.read
      end
    rescue SystemCallError => e
      raise Error, "cannot read #{name}: #{e.class}"
    end

    def validate_uploads!(data)
      names = @uploads.keys
      if data["test"].nil?
        unexpected = names & (TEST_FILES + PROOF_FILES)
        raise Error, "no test, but #{unexpected.join(', ')} uploaded" if unexpected.any?
      elsif @owner_id
        raise Error, "reused test needs matrix.json" unless names.include?("matrix.json")
        raise Error, "reused test cannot upload #{(names & TEST_FILES - %w[matrix.json]).join(', ')}" if (names & TEST_FILES - %w[matrix.json]).any?
      elsif (missing = OWN_TEST_FILES - names).any?
        raise Error, "own test needs #{missing.join(', ')}"
      end
    end

    def parse_proofs!
      @json = %w[matrix.json points.json bisect.json test.json custom_builds.json].filter_map do |name|
        upload = @uploads[name] or next
        [ name, parse_json(upload[:body].dup.force_encoding(Encoding::UTF_8), name) ]
      end.to_h
      %w[matrix.json points.json bisect.json test.json].each do |name|
        raise Error, "#{name}: not an object" if @json.key?(name) && !@json[name].is_a?(Hash)
      end
      raise Error, "custom_builds.json: not an object or array" if @json.key?("custom_builds.json") && ![ Hash, Array ].any? { |c| @json["custom_builds.json"].is_a?(c) }

      check_manifest(@json["test.json"]) if @json["test.json"]
      check_matrix(@json["matrix.json"]) if @json["matrix.json"]
      check_points(@json["points.json"]) if @json["points.json"]
      check_bisect(@json["bisect.json"]) if @json["bisect.json"]
      @json.each { |name, value| reject_nul!(value, name) }
    end

    def check_manifest(manifest)
      %w[kind module].each { |k| raise Error, "test.json: #{k} must be a string" unless manifest[k].is_a?(String) }
      raise Error, "test.json: tests must be an array" unless manifest["tests"].is_a?(Array)

      needs = manifest["needs"]
      if needs.is_a?(Hash) && needs["debug_patch"] == true && !@uploads.key?("debug.patch")
        raise Error, "test.json needs debug.patch, but it is not uploaded"
      end
    end

    def check_matrix(matrix)
      cells = matrix["cells"]
      raise Error, "matrix.json: cells must be an object" unless cells.is_a?(Hash)
      raise Error, "matrix.json: more than #{MAX_CELLS} cells" if cells.size > MAX_CELLS

      cells.each do |key, cell|
        raise Error, "matrix.json: bad cell key #{key.inspect}" unless key.match?(CELL_KEY)
        raise Error, "matrix.json: cell #{key} is not an object" unless cell.is_a?(Hash)
        raise Error, "matrix.json: cell #{key} has bad outcome" unless TriageCheck::OUTCOMES.include?(cell["outcome"])
        raise Error, "matrix.json: cell #{key} needs sha" unless cell.key?("sha") && (cell["sha"].nil? || cell["sha"].is_a?(String))
        raise Error, "matrix.json: cell #{key} has bad signature" unless cell["signature"].nil? || cell["signature"].is_a?(Hash)
        raise Error, "matrix.json: cell #{key} has bad custom" unless [ nil, true, false ].include?(cell["custom"])
      end
    end

    def check_points(points)
      missing = POINTS_KEYS - points.keys
      raise Error, "points.json: missing #{missing.join(', ')}" if missing.any?

      %w[commit parent version flavor].each { |k| raise Error, "points.json: #{k} must be a string" unless points[k].is_a?(String) }
      %w[commit_outcome parent_outcome].each do |k|
        raise Error, "points.json: bad #{k}" unless TriageCheck::OUTCOMES.include?(points[k])
      end
      raise Error, "points.json: proven must be boolean" unless [ true, false ].include?(points["proven"])
      proven = points["parent_outcome"] == "fail" && points["commit_outcome"] == "pass"
      raise Error, "points.json: proven does not match the outcomes" unless points["proven"] == proven
      raise Error, "points.json: signature must be an object" unless points["signature"].nil? || points["signature"].is_a?(Hash)
    end

    def check_bisect(bisect)
      missing = BISECT_KEYS - bisect.keys
      raise Error, "bisect.json: missing #{missing.join(', ')}" if missing.any?
      raise Error, "bisect.json: find must be fix or regression" unless %w[fix regression].include?(bisect["find"])
      raise Error, "bisect.json: first must be a string or null" unless bisect["first"].nil? || bisect["first"].is_a?(String)
      %w[version flavor old new].each { |k| raise Error, "bisect.json: #{k} must be a string" unless bisect[k].is_a?(String) }

      steps = bisect["steps"]
      raise Error, "bisect.json: steps must be an array" unless steps.is_a?(Array)
      raise Error, "bisect.json: more than #{MAX_STEPS} steps" if steps.size > MAX_STEPS
      raise Error, "bisect.json: a found commit needs steps" if bisect["first"] && steps.empty?
      return unless bisect["first"]

      steps.each do |step|
        raise Error, "bisect.json: each step needs sha and outcome" unless step.is_a?(Hash) && step.key?("sha") && step.key?("outcome")
      end
    end

    def store(data)
      cells = @json.dig("matrix.json", "cells") || {}
      points = @json["points.json"]
      proven = points && points["proven"]
      has_test = !data["test"].nil? && (cells.values.any? { |c| c["outcome"] == "fail" } || proven == true)

      attrs = {
        result: data, verdict: data["verdict"], repro_status: data.dig("repro", "status"), impact: data.dig("impact", "level"),
        hardening: data.dig("hardening", "is"), regression: data["regression"], test_topic_id: @owner_id, has_test:
      }
      store_files
      store_checks(cells, points)
      store_commits(data)
      attrs
    end

    def store_files
      @uploads.each do |name, up|
        TriageFile.create!(triage_run_id: @run.id, name:, kind: up[:kind], body: up[:body], byte_size: up[:body].bytesize)
      end
    end

    def store_checks(cells, points)
      now = Time.current
      base = { triage_run_id: @run.id, topic: @run.topic, source: "run", checked_at: now }
      cells.each do |key, cell|
        version, flavor = key.match(CELL_KEY).captures
        TriageCheck.create!(base.merge(version:, flavor:, sha: cell["sha"].presence, outcome: cell["outcome"],
                                       signature: cell["signature"], custom: cell["custom"] || false, at_commit: false))
      end
      return unless points

      at = base.merge(version: points["version"], flavor: points["flavor"], custom: true, at_commit: true)
      TriageCheck.create!(at.merge(sha: points["parent"].presence, outcome: points["parent_outcome"], signature: points["signature"]))
      TriageCheck.create!(at.merge(sha: points["commit"].presence, outcome: points["commit_outcome"]))
    end

    def store_commits(data)
      data.dig("fix", "commits").uniq { |c| c["sha"].downcase }.each { |c| store_commit("fix", c["sha"], c["version"]) }
      intro = data["introduced_by"]
      store_commit("introduced", intro["sha"], intro["version"]) if intro
    end

    def store_commit(role, sha, version)
      sha = sha.downcase
      found_by = found_by(role, sha)
      commit_id, full_sha = commit_for(sha)
      TriageCommit.create!(triage_run_id: @run.id, topic: @run.topic, role:, sha: full_sha || sha, version:, found_by:, commit_id:)
    end

    def found_by(role, sha)
      if role == "fix"
        points = @json["points.json"]
        points && points["proven"] == true && sha_match?(sha, points["commit"]) ? "bisect" : "agent"
      else
        bisect = @json["bisect.json"]
        bisect && bisect["find"] == "regression" && bisect["first"] && sha_match?(sha, bisect["first"]) ? "bisect" : "agent"
      end
    end

    def sha_match?(a, b)
      a, b = a.downcase, b.downcase
      short, long = [ a, b ].sort_by(&:size)
      short.size >= 8 && long.start_with?(short)
    end

    def commit_for(sha)
      return nil if sha.size < 8

      rows = Commit.where("sha LIKE ?", "#{Commit.sanitize_sql_like(sha)}%").limit(2).pluck(:id, :sha)
      rows.one? ? rows.first : nil
    end
  end
end
