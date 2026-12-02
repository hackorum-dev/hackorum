require "fileutils"
require "json"

module Triage
  module Processor
    class LocalRun
      Claim = Struct.new(:topic_id, :run_id, :mode, :prompt_version)

      LINE_CHARS = 300
      SUMMARY_CHARS = 600
      MESSAGE_LINES = 20
      SUMMARY_LINES = 12
      CONTROL = /[\x00-\x09\x0b-\x1f\x7f\u0080-\u009f\u200b-\u200f\u2028-\u202e\u2066-\u2069\ufeff]/

      def self.clean(text)
        text.to_s.dup.force_encoding(Encoding::UTF_8).scrub("?").gsub(CONTROL, "?")
      end

      def initialize(wiring:, topic_id:, out: $stdout, clock: -> { Time.now })
        @wiring = wiring
        @topic_id = topic_id
        @out = out
        @clock = clock
      end

      def call
        Triage::Box::Lock.hold(@wiring.root) { run }
      rescue Triage::Box::Lock::Busy => e
        print_line(e.message)
        1
      end

      private

      def run
        if (missing = Wiring.not_built(@wiring.root))
          print_line(missing)
          return 1
        end
        @wiring.runner.prepare_home!
        return 1 unless sandbox_holds?

        @paths = Paths.new(root: @wiring.root, topic_id: @topic_id, run_id: "local-#{@clock.call.to_i}")
        @paths.create!
        tar = fetch or return 1
        claim = Claim.new(@topic_id.to_i, @paths.run_id, "first", "local")
        report = @wiring.job_factory.call(paths: @paths, claim:).run(tar)
        # nothing uploads a local report: it is not left parked
        FileUtils.rm_f(@paths.parked) if report.kind == :upload
        case report.kind
        when :upload then report.result_path ? succeeded(report) : failed(report)
        else stopped(report)
        end
      rescue NoLogin => e
        print_line(e.message)
        1
      end

      def sandbox_holds?
        check = @wiring.sandbox_check or return true
        result = check.call
        return true if result.ok?

        print_line("#{@wiring.runner.name}'s sandbox does not hold:")
        result.failing.each { |line| print_line(line) }
        [ result.error, result.answer ].each { |text| print_line(text) unless text.to_s.empty? }
        print_line("run task triage-sandboxtest")
        false
      end

      def fetch
        @wiring.client.preview_bundle(@topic_id, to: File.join(@paths.ctl_dir, "download.tar.gz"))
      rescue Lineage::Processor::Client::Conflict
        discard("thread #{@topic_id} not found or not active")
      rescue Lineage::Processor::Client::Error => e
        discard(e.message)
      end

      def discard(message)
        print_line(message)
        @paths.remove!
        nil
      end

      def succeeded(report)
        result = read_result(report.result_path) or return unreadable
        fields = report.fields
        files = report.files.to_h
        summary = summary_hash(result, fields, files)
        begin
          File.write(File.join(@paths.ctl_dir, "summary.json"), JSON.pretty_generate(summary))
        rescue SystemCallError, TypeError, JSON::GeneratorError => e
          print_line("could not write the summary: #{e.message}")
          print_dirs
          return 1
        end
        print_result(result, fields, files, summary)
        0
      end

      def read_result(path)
        result = JSON.parse(File.read(path))
        @read_error = "not a JSON object" unless result.is_a?(Hash)
        result if result.is_a?(Hash)
      rescue SystemCallError, JSON::ParserError, TypeError => e
        @read_error = e.message
        nil
      end

      def unreadable
        print_line("could not read the result: #{@read_error}")
        print_dirs
        1
      end

      def summary_hash(result, fields, files)
        repro = result["repro"].to_h
        {
          "topic_id" => @topic_id.to_i, "run_id" => @paths.run_id, "model" => fields[:model], "effort" => fields[:effort],
          "duration_s" => fields[:duration_s], "input_tokens" => fields[:input_tokens],
          "cached_input_tokens" => fields[:cached_input_tokens], "output_tokens" => fields[:output_tokens],
          "verdict" => result["verdict"], "repro_status" => repro["status"], "impact_level" => result.dig("impact", "level"),
          "test" => test_kind(result), "fix_status" => result.dig("fix", "status"), "files" => files.keys,
          "job_dir" => @paths.job_dir, "ctl_dir" => @paths.ctl_dir
        }
      end

      def test_kind(result)
        test = result["test"]
        return "none" unless test.is_a?(Hash)

        test["reused_from"] ? "reused" : "own"
      end

      def print_result(result, fields, files, summary)
        print_line("verdict: #{result["verdict"]}")
        print_line("repro: #{summary["repro_status"] || "-"}")
        print_line("impact: #{impact_text(result["impact"])}")
        print_line("hardening: #{flag(result.dig("hardening", "is"))}  regression: #{flag(result["regression"])}  " \
                   "security: #{flag(result.dig("security", "is_security"))}")
        print_line("test: #{test_text(result)}")
        print_line("fix: #{fix_text(result["fix"])}")
        print_line("introduced by: #{introduced_text(result["introduced_by"])}")
        print_matrix(files)
        print_proof(files)
        print_line("tokens: #{fields[:input_tokens].to_i} in, #{fields[:cached_input_tokens].to_i} cached, " \
                   "#{fields[:output_tokens].to_i} out; #{fields[:duration_s].to_f.round} s")
        print_line(clip(result["summary"].to_s.lines.first(SUMMARY_LINES).join, SUMMARY_CHARS))
        print_dirs
      end

      def impact_text(impact)
        return "-" unless impact.is_a?(Hash)

        "#{impact["effect"]} / #{impact["reach"]} / #{impact["level"]}"
      end

      def flag(value) = value ? "yes" : "no"

      def test_text(result)
        case test_kind(result)
        when "reused" then "reused from #{result["test"]["reused_from"]}"
        else test_kind(result)
        end
      end

      def fix_text(fix)
        return "-" unless fix.is_a?(Hash)

        commits = Array(fix["commits"]).grep(Hash).map { |c| "#{c["sha"].to_s[0, 12]} (#{c["version"]})" }
        [ fix["status"], commits.join(", ").presence ].compact.join(": ")
      end

      def introduced_text(intro)
        return "-" unless intro.is_a?(Hash)

        "#{intro["sha"].to_s[0, 12]} (#{intro["version"]})"
      end

      def print_matrix(files)
        matrix = read_json(files["matrix.json"])
        return unless matrix.is_a?(Hash) && matrix["cells"].is_a?(Hash)

        expected = read_json(files["test.json"]).then { |t| t.is_a?(Hash) && t["expected"].is_a?(Hash) ? t["expected"] : {} }
        matrix["cells"].each do |key, cell|
          line = format("%-14s %-8s", key, cell.is_a?(Hash) ? cell["outcome"] : "?")
          line += " declared #{expected[key]}" if expected[key]
          print_line(line.rstrip)
        end
      end

      def print_proof(files)
        points = read_json(files["points.json"])
        return unless points.is_a?(Hash)

        print_line("proof: commit #{points["commit"].to_s[0, 12]}, parent #{points["parent_outcome"]}, " \
                   "commit #{points["commit_outcome"]}, proven #{points["proven"].inspect}")
      end

      def read_json(path)
        return unless path

        JSON.parse(File.read(path))
      rescue SystemCallError, JSON::ParserError
        nil
      end

      def failed(report)
        fields = report.fields
        print_line("failed: #{fields[:failure_kind]}")
        fields[:error_message].to_s.lines.first(MESSAGE_LINES).each { |l| print_line(l) }
        print_line("tokens: #{fields[:input_tokens].to_i} in, #{fields[:output_tokens].to_i} out; #{fields[:duration_s].to_f.round} s")
        print_dirs
        1
      end

      def stopped(report)
        begin
          @paths.remove!
          print_line("the run was interrupted (#{report.reason}) and dropped: a local run can not be resumed")
        rescue Paths::Error, SystemCallError => e
          print_line("the run was interrupted (#{report.reason}); it could not be dropped: #{e.message}")
          print_dirs
        end
        2
      end

      def print_dirs
        print_line("job dir: #{@paths.job_dir}")
        print_line("ctl dir: #{@paths.ctl_dir}")
      end

      def clip(text, limit)
        text.length > limit ? "#{text[0, limit]}..." : text
      end

      def print_line(text)
        self.class.clean(text).each_line do |line|
          line = line.chomp
          @out.puts(line.length > LINE_CHARS ? "#{line[0, LINE_CHARS]}..." : line)
        end
      end
    end
  end
end
