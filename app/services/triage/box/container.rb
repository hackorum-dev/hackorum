module Triage
  module Box
    class Container
      REFRESH_DIRS = %w[repo.git src build inst ccache].freeze
      RW_REFRESH = %w[src build inst ccache].freeze
      MECHANICAL_DIRS = %w[repo.git src build inst].freeze

      def initialize(mode:, root:, image:, engine:, job_dir: nil, env: {})
        @mode = mode
        @root = root
        @job_dir = job_dir
        @image = image
        @engine = engine
        @env = env
      end

      def argv(cmd)
        mounts, env = layout
        [
          @engine, "run", "--rm", "--network", "none", "--security-opt", "label=disable",
          "--pids-limit", ENV.fetch("TRIAGE_PIDS", "8192"),
          "--memory", ENV.fetch("TRIAGE_MEMORY", "48g"),
          "--cpus", ENV.fetch("TRIAGE_CPUS", "32"),
          "--shm-size", "4g",
          *user_args,
          *mounts.flat_map { |path, access| [ "-v", "#{path}:#{path}:#{access}" ] },
          *(@job_dir ? [ "-w", @job_dir ] : []),
          *env.merge(@env).flat_map { |key, value| [ "-e", "#{key}=#{value}" ] },
          @image, *cmd
        ]
      end

      private

      def layout
        case @mode
        when :refresh
          mounts = REFRESH_DIRS.to_h { |dir| [ path(dir), RW_REFRESH.include?(dir) ? "rw" : "ro" ] }
          [ mounts, { "PGT_ROOT" => @root, "PGT_ROLE" => "orchestrator", "PGT_CCACHE" => "rw" } ]
        when :mechanical
          raise ArgumentError, "mechanical mode needs a job_dir" unless @job_dir
          mounts = MECHANICAL_DIRS.to_h { |dir| [ path(dir), "ro" ] }.merge(@job_dir => "rw")
          [ mounts, { "PGT_ROOT" => @root, "PGT_JOB" => @job_dir, "PGT_ROLE" => "orchestrator", "PGT_CCACHE" => "off" } ]
        else
          raise ArgumentError, "unknown container mode #{@mode.inspect}"
        end
      end

      def path(dir)
        File.join(@root, dir)
      end

      def user_args
        if File.basename(@engine) == "podman"
          [ "--userns=keep-id" ]
        else
          [ "--user", "#{Process.uid}:#{Process.gid}" ]
        end
      end
    end
  end
end
