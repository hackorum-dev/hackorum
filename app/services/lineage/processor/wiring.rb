require "open3"

module Lineage
  module Processor
    # the members of a worker that runs codex once per job, on the image, mirror and login of the triage box
    class Wiring
      NotReady = Class.new(StandardError)
      Kind = Struct.new(:name, :stdin_file, :prompt, :schema, :mirror, keyword_init: true)

      KINDS = [
        Kind.new(name: "lineage", stdin_file: "README.md", mirror: true, schema: JobBundle::SCHEMA_PATH.to_s,
                 prompt: "Your instructions are the README.md of the working directory, given below. " \
                         "Your final message must be only the JSON object the output schema describes."),
        Kind.new(name: "classify", stdin_file: "prompt.md", mirror: false,
                 schema: Rails.root.join("config/classify/result.schema.json").to_s,
                 prompt: "Classify the mailing list thread given on stdin as its instructions say. " \
                         "Your final message must be only the JSON object the output schema describes.")
      ].each(&:freeze).to_h { |kind| [ kind.name, kind ] }.freeze
      # triage may be set to another runner
      LOGIN_TASK = "TRIAGE_RUNNER=codex task triage-login".freeze

      attr_reader :kind, :root, :config, :home

      def initialize(kind, root:, engine: Triage::Box.engine, image: Triage::Box.image, say: ->(_) { })
        @kind = KINDS.fetch(kind)
        @root = File.exist?(root) ? File.realpath(root) : File.expand_path(root)
        @engine = engine
        @image = image
        @say = say
        @config = Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, runner: "codex")
        @home = Triage::Processor::CodexHome.new(root: @root, login_task: LOGIN_TASK)
      end

      def self.jobs_root(root, kind) = File.join(root, kind)

      def paths(topic_id, run_id)
        Triage::Processor::Paths.new(root: self.class.jobs_root(@root, @kind.name), topic_id:, run_id:)
      end

      def mirror = (File.join(@root, "repo.git") if @kind.mirror)

      # with a box of its own: an abort sticks to it
      def runner(model:, effort:, timeout:)
        CodexRunner.new(kind: @kind, box:, home: @home, model:, effort:, timeout:, mirror:)
      end

      def completer = @kind.mirror ? BundleCompleter.new(repo_path: mirror) : Classify::NoopCompleter

      # before the first job of a process
      def ready!
        unless image?
          raise NotReady, "no image #{@image} (#{@engine}): run task triage-image"
        end
        raise NotReady, "no mirror at #{mirror}: run task triage-refresh" if mirror && !File.directory?(mirror)

        @home.ensure_login!
        result = StartCheck.at(wiring: self, box:, say: @say).call
        raise NotReady, "the check of the agent's sandbox failed: #{result.problem}" unless result.ok?
      rescue Triage::Processor::NoLogin => e
        raise NotReady, e.message
      end

      private

      def box
        Triage::Processor::ContainerBox.new(
          config: @config, root: @root, engine: @engine, image: @image,
          container_run: Triage::Processor::ContainerRun.new(engine: @engine)
        )
      end

      def image?
        _, status = Open3.capture2e(@engine, "image", "inspect", @image)
        status.success?
      rescue SystemCallError => e
        raise NotReady, "#{@engine} does not run: #{e.message}"
      end
    end
  end
end
