require "fileutils"

module Triage
  module Box
    module Lock
      class Busy < StandardError; end

      def self.hold(root)
        FileUtils.mkdir_p(root)
        File.open(File.join(root, "lock"), File::RDWR | File::CREAT, 0o644) do |file|
          raise Busy, "another triage job holds #{root}/lock" unless file.flock(File::LOCK_EX | File::LOCK_NB)
          begin
            yield
          ensure
            file.flock(File::LOCK_UN)
          end
        end
      end

      # one fetch at a time into a mirror, across processes; waits for its turn
      def self.fetch(mirror)
        File.open("#{mirror}.lock", File::RDWR | File::CREAT, 0o644) do |file|
          file.flock(File::LOCK_EX)
          yield
        end
      end

      def self.parked(root)
        Dir.glob(File.join(root, "jobs", "*", "*", "parked")).map { |path| File.dirname(path) }.sort
      end

      # for workers of a process that holds the lock itself
      module Held
        def self.hold(_root) = yield
        def self.parked(root) = Lock.parked(root)
      end
    end
  end
end
