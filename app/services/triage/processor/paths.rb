require "fileutils"

module Triage
  module Processor
    class Paths
      Error = Class.new(StandardError)
      # Linux O_PATH, which Ruby does not name; opens a symlink itself, so entries are stat-checked
      O_PATH = 0o10000000
      ID = /\A[A-Za-z0-9_-]+\z/

      attr_reader :root, :topic_id, :run_id

      def self.from_job_dir(root, job_dir)
        root = File.expand_path(root)
        job_dir = File.expand_path(job_dir)
        job_dir = File.realpath(job_dir) if File.exist?(job_dir)
        root = File.realpath(root) if File.exist?(root)
        rel = job_dir.delete_prefix("#{root}/")
        parts = rel.split("/")
        raise ArgumentError, "not a job dir: #{job_dir}" unless rel != job_dir && parts.size == 3 && parts[0] == "jobs"
        new(root: root, topic_id: parts[1], run_id: parts[2])
      end

      def initialize(root:, topic_id:, run_id:)
        [ topic_id, run_id ].each do |id|
          raise ArgumentError, "bad id #{id.inspect}" unless id.to_s.match?(ID)
        end
        @root = File.expand_path(root)
        @topic_id = topic_id.to_s
        @run_id = run_id.to_s
      end

      def job_dir = File.join(root, "jobs", topic_id, run_id)
      def ctl_dir = File.join(root, "ctl", topic_id, run_id)
      def home = File.join(ctl_dir, "home")
      def proxy_dir = File.join(ctl_dir, "proxy")
      def env_file = File.join(ctl_dir, "env.json")
      def verify_env_file = File.join(ctl_dir, "env.verify.json")
      def bundle = File.join(ctl_dir, "bundle.tar.gz")
      def state = File.join(ctl_dir, "state.json")
      def result = File.join(ctl_dir, "result.json")
      def verified = File.join(ctl_dir, "verified.json")
      def report = File.join(ctl_dir, "report.json")
      def parked = File.join(job_dir, "parked")
      def uploaded = File.join(job_dir, "uploaded")
      def events(n) = File.join(ctl_dir, "events-#{n}.jsonl")
      def stderr(n) = File.join(ctl_dir, "stderr-#{n}.txt")

      def create!
        FileUtils.mkdir_p(job_dir, mode: 0755)
        FileUtils.mkdir_p(ctl_dir, mode: 0700)
        File.chmod(0755, job_dir)
        File.chmod(0700, ctl_dir)
        self
      end

      def remove!(job: true, ctl: true)
        dirs = [ (job_dir if job), (ctl_dir if ctl) ].compact
        stayed = dirs.select do |dir|
          FileUtils.rm_rf(dir)
          next false unless present?(dir)
          open_up(dir)
          FileUtils.rm_rf(dir)
          present?(dir)
        end
        raise Error, "can not remove #{stayed.join(", ")}" if stayed.any?
      end

      private

      def present?(path)
        File.exist?(path) || File.symlink?(path)
      end

      def open_up(path)
        fd = IO.sysopen(path, O_PATH | File::NOFOLLOW)
        begin
          via = "/proc/self/fd/#{fd}"
          return unless File.stat(via).directory?
          File.chmod(0o700, via)
          Dir.children(via).each { |name| open_up(File.join(via, name)) }
        ensure
          IO.for_fd(fd).close
        end
      rescue SystemCallError
        nil
      end
    end
  end
end
