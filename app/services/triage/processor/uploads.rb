require "fileutils"

module Triage
  module Processor
    class Uploads
      TAIL_BYTES = Triage::Ingestor::MAX_LOG_BYTES
      AGENT_LOGS = %w[logs/agent-events.txt logs/agent-stderr.txt logs/proxy.txt].freeze

      def initialize(config:)
        @config = config
      end

      def collect(paths, result, outcome, last_turn:)
        @paths = paths
        @tails = nil
        @job = real(paths.job_dir)
        @ctl = real(paths.ctl_dir)
        @verified = File.join(@ctl, File.basename(Verifier.verified_dir(paths)))
        files = {}
        own_test_files(files) if own_test?(result)
        extra_file(files, "matrix.json", outcome.matrix)
        extra_file(files, "points.json", outcome.points)
        extra_file(files, "bisect.json", outcome.bisect)
        take(files, "custom_builds.json", File.join(@job, "custom_builds.json"), @job, limit: true)
        agent = agent_logs(last_turn)
        room = [ @config.max_log_files - agent.size, Triage::Ingestor::MAX_FILES - files.size - agent.size ].min
        cell_logs(outcome.matrix, room).each { |name, path| files[name] = path }
        agent.each { |name, path| files[name] = path }
        files
      end

      private

      def real(path)
        File.realpath(path)
      rescue SystemCallError
        File.expand_path(path)
      end

      def own_test?(result)
        test = result["test"]
        test.is_a?(Hash) && test["reused_from"].nil?
      end

      def own_test_files(files)
        %w[test.json test.patch debug.patch].each { |name| verified_file(files, name) }
      end

      def extra_file(files, name, data)
        verified_file(files, name) if data
      end

      def verified_file(files, name)
        take(files, name, File.join(@verified, name), @verified, limit: true)
      end

      def take(files, name, path, dir, limit:, nonempty: false)
        return false unless plain?(path, dir)
        size = File.lstat(path).size
        return false if limit && size > Triage::Ingestor::MAX_FILE_BYTES
        return false if nonempty && size.zero?
        files[name] = path
        true
      end

      def plain?(path, dir)
        st = File.lstat(path)
        return false unless st.file? && st.nlink == 1
        File.realpath(File.dirname(path)) == dir
      rescue SystemCallError
        false
      end

      def agent_logs(last_turn)
        sources = {
          AGENT_LOGS[0] => @paths.events(last_turn),
          AGENT_LOGS[1] => @paths.stderr(last_turn),
          AGENT_LOGS[2] => File.join(@paths.proxy_dir, "proxy.log")
        }
        sources.each_with_object({}) do |(name, path), found|
          dir = File.dirname(path) == @paths.ctl_dir ? @ctl : File.join(@ctl, File.basename(File.dirname(path)))
          next unless take({}, name, path, dir, limit: false, nonempty: true)
          found[name] = capped(name, path)
        end
      end

      def cell_logs(matrix, room)
        found = {}
        return found unless matrix.is_a?(Hash) && matrix["cells"].is_a?(Hash) && room > 0
        cells = matrix["cells"].sort_by { |target, _| target.to_s }.select { |_, cell| cell.is_a?(Hash) }
        cells = cells.partition { |_, cell| cell["outcome"] != "pass" }.flatten(1)
        logs_dir = File.join(@verified, "logs")
        cells.each do |_, cell|
          break if found.size >= room
          name = cell["log"]
          next unless name.is_a?(String) && name.match?(Triage::Ingestor::LOG_NAME)
          next if found.key?(name) || AGENT_LOGS.include?(name)
          path = File.join(@verified, name)
          found[name] = path if plain?(path, logs_dir)
        end
        found
      end

      def capped(name, path)
        size = File.lstat(path).size
        return path if size <= TAIL_BYTES
        tail_dir = File.join(@paths.ctl_dir, "upload")
        unless @tails
          FileUtils.rm_rf(tail_dir)
          Dir.mkdir(tail_dir, 0o700)
          @tails = true
        end
        copy = File.join(tail_dir, name.tr("/", "_"))
        File.open(path, File::RDONLY | File::NOFOLLOW | File::BINARY) do |src|
          src.seek(size - TAIL_BYTES)
          File.open(copy, "wb", 0o600) { |dst| IO.copy_stream(src, dst, TAIL_BYTES) }
        end
        copy
      end
    end
  end
end
