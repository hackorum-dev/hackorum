require "delegate"

module Triage
  module Processor
    module Wiring
      Set = Struct.new(:config, :root, :client, :container_run, :box, :home, :runner, :quota, :completer,
                       :verifier, :uploads, :job_factory, :sandbox_check, keyword_init: true)

      # runner name -> [home, runner, quota, sandbox check]
      RUNNERS = {
        "codex" => [ CodexHome, Triage::CodexRunner, CodexQuota, CodexSandboxCheck ],
        "claude" => [ ClaudeHome, Triage::ClaudeRunner, ClaudeQuota, ClaudeSandboxCheck ]
      }.freeze

      # abort! sticks to a container run: renew! puts a fresh set behind the same runner, quota and factory
      class PerJob
        attr_reader :set, :runner, :quota, :job_factory

        def initialize(build)
          @build = build
          @set = build.call
          @runner = SimpleDelegator.new(@set.runner)
          @quota = SimpleDelegator.new(@set.quota)
          @job_factory = ->(paths:, claim:) { @set.job_factory.call(paths:, claim:) }
        end

        def renew!
          @set = @build.call
          @runner.__setobj__(@set.runner)
          @quota.__setobj__(@set.quota)
          @set
        end
      end

      def self.build(config:, root:, server:, token:, stop:, say:)
        root = File.exist?(root) ? File.realpath(root) : File.expand_path(root)
        engine = Triage::Box.engine
        container_run = ContainerRun.new(engine:)
        box = ContainerBox.new(config:, root:, container_run:, engine:)
        home_class, runner_class, quota_class, = RUNNERS.fetch(config.runner)
        home = home_class.new(root:)
        runner = runner_class.new(config:, box:, home:)
        quota = quota_class.new(config:, home:)
        completer = Completer.new(root:, config:)
        verifier = Verifier.new(config:, box:)
        uploads = Uploads.new(config:)
        client = Client.new(server:, token:) if server.present? && token.present?
        job_factory = lambda do |paths:, claim:|
          Job.new(paths:, claim:, config:, runner:, completer:, verifier:, uploads:, home:, quota:, stop:, say:)
        end
        # nil when the user turned the check off
        sandbox_check = -> { sandbox_check_for(config:, root:, box:, home:, say:).call } if config.sandbox_preflight
        Set.new(config:, root:, client:, container_run:, box:, home:, runner:, quota:, completer:, verifier:,
                uploads:, job_factory:, sandbox_check:)
      end

      def self.sandbox_check_for(config:, root:, box:, home:, say:)
        RUNNERS.fetch(config.runner).last.at(root:, config:, box:, home:, say:)
      end

      def self.per_job(**options) = PerJob.new(-> { build(**options) })

      # -> the message when the box under root has no mirror or no installs, else nil
      def self.not_built(root)
        return nil if File.directory?(File.join(root, "repo.git")) && File.file?(File.join(root, "inst", "builds.json"))

        "the triage box is not built: run task triage-refresh"
      end
    end
  end
end
