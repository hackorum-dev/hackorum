require "fileutils"

module Triage
  module Processor
    class AgyBox
      attr_reader :engine, :root

      def initialize(config:, root:, container_run:, engine: Triage::Box.engine, image: Triage::Box.image, proxy_class: Proxy)
        @config = config
        @root = root
        @container_run = container_run
        @engine = engine
        @image = image
        @proxy_class = proxy_class
      end

      def run(mode:, cmd:, home:, name:, timeout:, out:, err:, proxy_dir:, job_dir: nil, env_file: nil, home_env: "HOME",
              workdir: nil)
        raise ArgumentError, "mode must be :agent or :quota" unless %i[agent quota].include?(mode)

        container = build(mode:, job_dir:, home:, proxy_dir:, env_file:, name:, home_env:, workdir:)
        FileUtils.mkdir_p(proxy_dir)
        proxy = @proxy_class.new(
          socket_path: File.join(proxy_dir, "proxy.sock"), allow: @config.allow, log_path: File.join(proxy_dir, "proxy.log")
        )
        begin
          proxy.start
          @container_run.call(container.argv(cmd), name:, timeout:, out:, err:)
        ensure
          proxy.stop
        end
      end

      def mechanical(job_dir:, cmd:, name:, timeout:, out:, err:, env_file: nil)
        container = build(mode: :mechanical, job_dir:, env_file:, name:)
        @container_run.call(container.argv(cmd), name:, timeout:, out:, err:)
      end

      def abort!
        @container_run.abort!
      end

      private

      def build(mode:, name:, job_dir: nil, home: nil, proxy_dir: nil, env_file: nil, home_env: "HOME", workdir: nil)
        Triage::Box::Container.new(
          mode:, root: @root, image: @image, engine: @engine, job_dir:, home:, proxy_dir:, env_file:, name:, home_env:,
          workdir:, extra_args: mode == :agent ? @config.agent_container_args : []
        )
      end
    end
  end
end
