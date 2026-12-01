require "open3"

module Triage
  module Processor
    module FreeSpace
      Error = Class.new(StandardError)

      # -> GB (2**30 bytes) free for an unprivileged user on the filesystem of path
      def self.gb(path, run: ->(argv) { Open3.capture3(*argv) })
        out, err, status = run.call([ "df", "-Pk", "--", path.to_s ])
        raise Error, "df failed: #{err.to_s.lines.first.to_s.strip}" unless status.success?

        parse(out)
      rescue SystemCallError => e
        raise Error, e.message
      end

      # POSIX df: a head line, then the filesystem, its size, used and available kB, use%, mount point
      def self.parse(text)
        line = text.to_s.lines[1].to_s
        m = line.match(/\s(\d+)\s+(\d+)\s+(\d+)\s+\d+%\s/) or raise Error, "df output not understood: #{line.strip[0, 200]}"
        m[3].to_i / (1024.0 * 1024)
      end
    end
  end
end
