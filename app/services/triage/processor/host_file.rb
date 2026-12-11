require "fileutils"
require "json"
require "securerandom"

module Triage
  module Processor
    # host-owned files that several worker threads or processes may write, and files the agent could have replaced
    module HostFile
      Error = Class.new(StandardError)
      Missing = Class.new(Error)

      module_function

      # the bytes of a regular file, links never followed and a FIFO never waited on; Error for anything else and
      # for more than cap bytes (tail: the last cap bytes instead). utf8: valid UTF-8 text, json: its parsed value
      def read(path, cap:, tail: false, utf8: false, json: false)
        stat = File.lstat(path)
        raise Error, "is not a regular file" unless stat.file?
        raise Error, "is too large" if !tail && stat.size > cap

        bytes = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK, binmode: true) do |f|
          raise Error, "is not a regular file" unless f.stat.file?

          f.seek([ f.size - cap, 0 ].max) if tail
          f.read(tail ? cap : cap + 1).to_s
        end
        raise Error, "is too large" if bytes.bytesize > cap
        return bytes unless utf8 || json

        text = bytes.force_encoding(Encoding::UTF_8)
        raise Error, "is not valid UTF-8" unless text.valid_encoding?

        json ? JSON.parse(text) : text
      rescue Errno::ENOENT
        raise Missing, "is missing"
      rescue JSON::ParserError
        raise Error, "is not valid JSON"
      rescue SystemCallError, IOError
        raise Error, "is unreadable"
      end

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

      # a directory itself, not a link to one
      def real_dir?(path)
        File.lstat(path).directory?
      rescue SystemCallError
        false
      end
    end
  end
end
