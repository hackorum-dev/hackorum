require "tempfile"

module Triage
  module Box
    class Container
      REFRESH_DIRS = %w[repo.git src build inst ccache].freeze
      RW_REFRESH = %w[src build inst ccache].freeze
      MECHANICAL_DIRS = %w[repo.git src build inst].freeze

      PROXY_URL = "http://127.0.0.1:3128".freeze
      NAME_PATTERN = /\A[a-zA-Z0-9][a-zA-Z0-9_.-]*\z/
      HOME_ENV_PATTERN = /\A(([A-Z][A-Z0-9_]*_)?HOME|CLAUDE_CONFIG_DIR)\z/

      # extra_args go to the engine after the fixed arguments, before the image; home_env names the variable that
      # points at the home (HOME stays the image's when it is another one)
      def initialize(mode:, root:, image:, engine:, job_dir: nil, env: {}, name: nil, home: nil, proxy_dir: nil, env_file: nil,
                     mirror: nil, stdin: false, extra_args: [], home_env: "HOME")
        @mode = mode
        @root = root.to_s
        @job_dir = job_dir&.to_s
        @image = image
        @engine = engine
        @env = env
        @name = name
        @home = home&.to_s
        @proxy_dir = proxy_dir&.to_s
        @env_file = env_file&.to_s
        @mirror = mirror&.to_s
        @stdin = stdin
        @extra_args = extra_args
        @home_env = home_env
      end

      def argv(cmd)
        mounts, env, workdir = layout
        check_names
        [
          @engine, "run", "--rm", *(@name ? [ "--name", @name ] : []),
          *(@mode == :login ? [ "-it" ] : %w[--network none]),
          *(@stdin ? [ "-i" ] : []),
          "--security-opt", "label=disable",
          "--security-opt", "no-new-privileges", "--cap-drop", "ALL",
          "--pids-limit", ENV.fetch("TRIAGE_PIDS", "8192"),
          "--memory", ENV.fetch("TRIAGE_MEMORY", "48g"),
          "--cpus", ENV.fetch("TRIAGE_CPUS", "32"),
          "--shm-size", "4g",
          *user_args,
          *mounts.map { |host, (target, access)| [ "-v", "#{host}:#{target}:#{access}" ] }.flatten,
          *(workdir ? [ "-w", workdir ] : []),
          *env.merge(@env).flat_map { |key, value| [ "-e", "#{key}=#{value}" ] },
          *@extra_args,
          @image, *cmd
        ]
      end

      private

      def layout
        case @mode
        when :refresh
          mounts = REFRESH_DIRS.to_h { |dir| [ path(dir), [ path(dir), RW_REFRESH.include?(dir) ? "rw" : "ro" ] ] }
          [ mounts, { "PGT_ROOT" => @root, "PGT_ROLE" => "orchestrator", "PGT_CCACHE" => "rw" }, @job_dir ]
        when :mechanical
          raise ArgumentError, "mechanical mode needs a job_dir" unless @job_dir
          mounts = readonly_mounts.merge(@job_dir => [ @job_dir, "rw" ])
          mounts[@env_file] = [ "#{@job_dir}/env.json", "ro" ] if @env_file
          [ mounts, { "PGT_ROOT" => @root, "PGT_JOB" => @job_dir, "PGT_ROLE" => "orchestrator", "PGT_CCACHE" => "off" }, @job_dir ]
        when :agent
          require_args(:job_dir, :home, :proxy_dir, :env_file)
          mounts = readonly_mounts.merge(
            @job_dir => [ @job_dir, "rw" ], @home => [ @home, "rw" ], @proxy_dir => [ @proxy_dir, "ro" ],
            @env_file => [ "#{@job_dir}/env.json", "ro" ]
          )
          env = { "PGT_ROOT" => @root, "PGT_JOB" => @job_dir, "PGT_ROLE" => "agent", "PGT_CCACHE" => "off", @home_env => @home }
          [ mounts, env.merge(proxy_env), @job_dir ]
        when :analysis
          require_args(:job_dir, :home, :proxy_dir)
          mounts = { @job_dir => [ @job_dir, "rw" ], @home => [ @home, "rw" ], @proxy_dir => [ @proxy_dir, "ro" ] }
          mounts[@mirror] = [ @mirror, "ro" ] if @mirror
          [ mounts, { @home_env => @home }.merge(proxy_env), @job_dir ]
        when :login
          require_args(:home)
          [ { @home => [ @home, "rw" ] }, { @home_env => @home }, @home ]
        else
          raise ArgumentError, "unknown container mode #{@mode.inspect}"
        end
      end

      def readonly_mounts
        MECHANICAL_DIRS.to_h { |dir| [ path(dir), [ path(dir), "ro" ] ] }
      end

      def proxy_env
        {
          "TRIAGE_PROXY_SOCK" => "#{@proxy_dir}/proxy.sock",
          "HTTPS_PROXY" => PROXY_URL, "HTTP_PROXY" => PROXY_URL, "https_proxy" => PROXY_URL, "http_proxy" => PROXY_URL,
          "NO_PROXY" => "127.0.0.1,localhost", "no_proxy" => "127.0.0.1,localhost"
        }
      end

      def require_args(*names)
        names.each do |arg|
          raise ArgumentError, "#{@mode} mode needs #{arg}" if instance_variable_get(:"@#{arg}").nil?
        end
      end

      def check_names
        unless @extra_args.is_a?(Array) && @extra_args.all? { |arg| arg.is_a?(String) && !arg.include?("\n") }
          raise ArgumentError, "extra args must be strings without a newline: #{@extra_args.inspect}"
        end
        if @name && !NAME_PATTERN.match?(@name)
          raise ArgumentError, "bad container name #{@name.inspect}"
        end
        raise ArgumentError, "bad home variable #{@home_env.inspect}" unless HOME_ENV_PATTERN.match?(@home_env.to_s)
        given = { root: @root, job_dir: @job_dir, home: @home, proxy_dir: @proxy_dir, env_file: @env_file, mirror: @mirror }.compact
        given.each do |arg, value|
          raise ArgumentError, "#{arg} must not contain ':' or newlines: #{value.inspect}" if value.match?(/[:\n]/)
        end
        mounted = given.except(:root, :mirror).values
        taken = mounted + MECHANICAL_DIRS.map { |dir| path(dir) }
        dup = mounted.find { |value| taken.count(value) > 1 }
        raise ArgumentError, "paths must be distinct mount sources: #{dup}" if dup
      end

      def path(dir)
        File.join(@root, dir)
      end

      # Keep the file outside the writable mounts. Publish it atomically for concurrent launches.
      def passwd_file
        target = path("passwd-#{Process.uid}-#{Process.gid}")
        Tempfile.create("passwd", @root) do |file|
          file.puts "root:x:0:0:root:/root:/bin/sh"
          file.puts "triage:x:#{Process.uid}:#{Process.gid}:triage:/tmp:/bin/sh"
          file.chmod(0o444)
          file.close
          File.rename(file.path, target)
        end
        target
      end

      def user_args
        raise ArgumentError, "refusing to run triage as root" if Process.uid.zero?

        podman = File.basename(@engine) == "podman"
        args = podman ? [ "--userns=keep-id" ] : [ "--user", "#{Process.uid}:#{Process.gid}" ]
        if @mode == :analysis
          args << "--pull=never"
          # what podman adds of the host on its own
          args += %w[--http-proxy=false --passwd=false --no-hosts] if podman
        end
        args += [ "-v", "#{passwd_file}:/etc/passwd:ro" ] if @mode == :analysis || (!podman && @mode != :login)
        args
      end
    end
  end
end
