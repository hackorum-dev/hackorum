require "fileutils"
require "open3"

module Triage
  module Box
    class Parked < StandardError; end

    def self.root
      value = ENV["TRIAGE_ROOT"].to_s
      raise ArgumentError, "TRIAGE_ROOT is not set: put it in .env.triage (see .env.triage.example)" if value.empty?

      value
    end

    def self.image
      ENV.fetch("TRIAGE_IMAGE", "hackorum-triage")
    end

    def self.engine
      ENV["ENGINE"] || (on_path?("podman") ? "podman" : "docker")
    end

    VERSION = /\A[0-9A-Za-z][0-9A-Za-z.+-]*\z/

    # codex and claude come from npm inside the image
    def self.build_image(spawn, context:, out: $stdout)
      codex_version = ENV["TRIAGE_CODEX_VERSION"].to_s
      unless codex_version.empty? || codex_version.match?(VERSION)
        raise ArgumentError, "TRIAGE_CODEX_VERSION is not a version: #{codex_version.inspect}"
      end
      claude_version = ENV["TRIAGE_CLAUDE_VERSION"].to_s
      unless claude_version.empty? || claude_version.match?(VERSION)
        raise ArgumentError, "TRIAGE_CLAUDE_VERSION is not a version: #{claude_version.inspect}"
      end

      argv = [ engine, "build" ]
      argv += [ "--build-arg", "CODEX_VERSION=#{codex_version}" ] unless codex_version.empty?
      argv += [ "--build-arg", "CLAUDE_VERSION=#{claude_version}" ] unless claude_version.empty?

      out.puts "codex: npm @openai/codex@#{codex_version.empty? ? "<the Containerfile's CODEX_VERSION>" : codex_version}"
      out.puts "claude: npm @anthropic-ai/claude-code@#{claude_version.empty? ? "<the Containerfile's CLAUDE_VERSION>" : claude_version}"
      spawn.call(argv + [ "-t", image, "-f", File.join(context, "Containerfile"), context ])
    end

    def self.on_path?(name)
      ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).any? { |dir| File.executable?(File.join(dir, name)) }
    end

    def self.refresh!(args, spawn:, root: Box.root, upstream: ENV.fetch("TRIAGE_UPSTREAM", "https://github.com/postgres/postgres.git"))
      root = File.expand_path(root)
      ensure_not_parked(root)

      Lock.hold(root) do
        ensure_not_parked(root)
        root = File.realpath(root)
        prepare(root, upstream)
        container = Container.new(mode: :refresh, root:, image: Box.image, engine: Box.engine)
        spawn.call(container.argv([ "pgt", "refresh", *args ]))
      end
    end

    def self.mechanical!(job_dir, cmd, spawn:, root: Box.root)
      root = File.expand_path(root)
      root = File.realpath(root) if File.directory?(root)
      real = File.realpath(job_dir) if File.directory?(job_dir)
      unless real&.match?(%r{\A#{Regexp.escape(root)}/jobs/[^/]+/[^/]+\z})
        raise ArgumentError, "job dir must be an existing #{root}/jobs/<topic>/<run>: #{job_dir}"
      end

      Lock.hold(root) do
        container = Container.new(mode: :mechanical, root:, job_dir: real, image: Box.image, engine: Box.engine)
        spawn.call(container.argv(cmd))
      end
    end

    def self.ensure_not_parked(root)
      parked = Lock.parked(root)
      raise Parked, "parked jobs, resolve them first: #{parked.join(' ')}" unless parked.empty?
    end

    def self.prepare(root, upstream)
      %w[src build inst ccache jobs].each { |dir| FileUtils.mkdir_p(File.join(root, dir)) }
      link = File.join(root, "builds.json")
      File.symlink("inst/builds.json", link) unless File.symlink?(link)
      repo = File.join(root, "repo.git")
      Lock.fetch(repo) do
        if File.exist?(repo)
          git("-C", repo, "fetch", "--prune")
        else
          warn "cloning #{upstream} into #{repo} ..."
          git("clone", "--mirror", upstream, repo)
        end
      end
    end

    def self.git(*args)
      out, status = Open3.capture2e("git", *args)
      raise "git #{args.join(' ')} failed: #{out}" unless status.success?
    end

    private_class_method :ensure_not_parked, :prepare, :git, :on_path?
  end
end
