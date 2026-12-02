require "delegate"

module Triage
  module Processor
    module Wiring
      Set = Struct.new(:config, :root, :client, :container_run, :box, :home, :runner, :quota, :completer,
                       :verifier, :uploads, :job_factory, :sandbox_check, keyword_init: true)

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
        box = AgyBox.new(config:, root:, container_run:, engine:)
        home, runner, quota = agent(config:, root:, box:)
        completer = Completer.new(root:, config:)
        verifier = Verifier.new(config:, agy_box: box)
        uploads = Uploads.new(config:)
        client = Client.new(server:, token:) if server.present? && token.present?
        job_factory = lambda do |paths:, claim:|
          Job.new(paths:, claim:, config:, runner:, completer:, verifier:, uploads:, home:, quota:, stop:, say:)
        end
        # nil when there is no sandbox to check or the user turned the check off
        sandbox_check = if config.sandbox_preflight && !config.skip_permissions
          -> { sandbox_check_for(config:, root:, box:, home:, say:).call }
        end
        Set.new(config:, root:, client:, container_run:, box:, home:, runner:, quota:, completer:, verifier:,
                uploads:, job_factory:, sandbox_check:)
      end

      # -> [home, runner, quota] of the configured runner
      def self.agent(config:, root:, box:)
        case config.runner
        when "codex"
          home = CodexHome.new(root:)
          [ home, Triage::CodexRunner.new(config:, agy_box: box, codex_home: home),
            CodexQuota.new(config:, codex_home: home, root:) ]
        when "claude"
          home = ClaudeHome.new(root:)
          [ home, Triage::ClaudeRunner.new(config:, agy_box: box, claude_home: home),
            ClaudeQuota.new(config:, claude_home: home) ]
        else
          home = AgyHome.new(root:)
          [ home, Triage::AgyRunner.new(config:, agy_box: box, agy_home: home),
            Quota.new(config:, agy_box: box, agy_home: home, root:) ]
        end
      end

      def self.sandbox_check_for(config:, root:, box:, home:, say:)
        case config.runner
        when "codex" then CodexSandboxCheck.at(root:, config:, agy_box: box, codex_home: home, say:)
        when "claude" then ClaudeSandboxCheck.at(root:, config:, agy_box: box, claude_home: home, say:)
        else SandboxCheck.at(root:, config:, agy_box: box, agy_home: home, say:)
        end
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
