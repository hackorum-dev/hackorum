require "fileutils"

module Triage
  module Processor
    # the agent's and the verifier's containers, each run behind its own proxy
    class ContainerBox
      attr_reader :engine, :root

      def initialize(config:, root:, container_run:, engine: Triage::Box.engine, image: Triage::Box.image, proxy_class: Proxy)
        @config = config
        @root = root
        @container_run = container_run
        @engine = engine
        @image = image
        @proxy_class = proxy_class
      end

      def run(cmd:, home:, name:, timeout:, out:, err:, proxy_dir:, job_dir:, env_file:, home_env: "HOME")
        container = build(mode: :agent, job_dir:, home:, proxy_dir:, env_file:, name:, home_env:)
        behind_proxy(proxy_dir) { @container_run.call(container.argv(cmd), name:, timeout:, out:, err:) }
      end

      # an agent without the PostgreSQL trees
      def analyse(cmd:, home:, name:, timeout:, out:, err:, proxy_dir:, job_dir:, home_env:, mirror: nil, stdin: nil)
        container = build(mode: :analysis, job_dir:, home:, proxy_dir:, name:, home_env:, mirror:, stdin: !stdin.nil?)
        behind_proxy(proxy_dir) do
          @container_run.call(container.argv(cmd), name:, timeout:, out:, err:, stdin: stdin || File::NULL)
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

      def behind_proxy(dir)
        FileUtils.mkdir_p(dir)
        proxy = @proxy_class.new(
          socket_path: File.join(dir, "proxy.sock"), allow: @config.allow, log_path: File.join(dir, "proxy.log")
        )
        begin
          proxy.start
          yield
        ensure
          proxy.stop
        end
      end

      def build(mode:, name:, job_dir:, env_file: nil, home: nil, proxy_dir: nil, home_env: "HOME", mirror: nil, stdin: false)
        Triage::Box::Container.new(
          mode:, root: @root, image: @image, engine: @engine, job_dir:, home:, proxy_dir:, env_file:, name:, home_env:,
          mirror:, stdin:, extra_args: mode == :mechanical ? [] : @config.agent_args(@engine)
        )
      end
    end
  end
end
