require "fileutils"
require "securerandom"

module Triage
  module Processor
    # host-owned files that several worker threads or processes may write
    module HostFile
      module_function

      # replaces path at once, or a link at its name; the temp name is unique per call
      def write(path, bytes, mode: 0o600)
        tmp = File.join(File.dirname(path), ".#{File.basename(path)}.#{Process.pid}-#{SecureRandom.hex(4)}")
        File.open(tmp, File::CREAT | File::EXCL | File::WRONLY | File::NOFOLLOW, mode, binmode: true) do |f|
          f.write(bytes)
          f.fsync
        end
        File.rename(tmp, path)
        nil
      ensure
        FileUtils.rm_f(tmp) if tmp
      end

      # exclusive lock on a sidecar file, so the lock survives the rename of path itself
      def locked(path)
        dir = File.dirname(path)
        FileUtils.mkdir_p(dir)
        lock = File.join(dir, ".#{File.basename(path)}.lock")
        File.open(lock, File::CREAT | File::RDWR | File::NOFOLLOW, 0o600) do |f|
          f.flock(File::LOCK_EX)
          yield
        end
      end
    end
  end
end
