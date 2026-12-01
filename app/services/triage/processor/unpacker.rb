require "fileutils"
require "json"

module Triage
  module Processor
    class Unpacker
      Error = Class.new(StandardError)

      DEADLINE_S = 300
      SCHEMA_FILE = "result.schema.json".freeze
      SCHEMA_BYTES = 1024 * 1024
      ERR_BYTES = 4096

      def self.schema_copy(paths) = File.join(paths.ctl_dir, SCHEMA_FILE)

      def initialize(deadline_s: DEADLINE_S)
        @deadline_s = deadline_s
      end

      def call(paths, tar_path)
        FileUtils.mv(tar_path, paths.bundle) unless File.expand_path(tar_path) == paths.bundle
        extract(paths)
        odd = []
        find_odd(paths.job_dir, odd)
        odd.each { |path| File.unlink(path) }
        copy_schema(paths)
      end

      private

      def extract(paths)
        err = File.join(paths.ctl_dir, "tar.err")
        pid = Process.spawn("tar", "-xzf", paths.bundle, "-C", paths.job_dir, "--no-same-owner", "--no-same-permissions",
                            in: File::NULL, out: File::NULL, err: [ err, "w" ], pgroup: true)
        waiter = Process.detach(pid)
        raise Error, "tar did not finish within #{@deadline_s}s" unless waiter.join(@deadline_s)
        raise Error, "bundle can not be extracted: #{first_line(err)}" unless waiter.value.success?
      ensure
        if waiter&.alive?
          kill(pid)
          waiter.join
        end
      end

      def kill(pid)
        Process.kill("KILL", -pid)
      rescue SystemCallError
        nil
      end

      def first_line(file)
        File.open(file, "rb") { |f| f.read(ERR_BYTES) }.to_s.force_encoding(Encoding::UTF_8).scrub.lines.first.to_s.strip
      rescue SystemCallError
        ""
      end

      def find_odd(dir, odd)
        Dir.children(dir).each do |name|
          path = File.join(dir, name)
          stat = File.lstat(path)
          if stat.directory? then find_odd(path, odd)
          elsif !stat.file? || stat.nlink != 1 then odd << path
          end
        end
      end

      def copy_schema(paths)
        source = File.join(paths.job_dir, SCHEMA_FILE)
        raise Error, "the bundle has no #{SCHEMA_FILE}" unless File.exist?(source)

        data = read_plain(source)
        raise Error, "#{SCHEMA_FILE} is not a readable regular file of at most #{SCHEMA_BYTES} bytes" unless data
        raise Error, "#{SCHEMA_FILE} is not a JSON object" unless JSON.parse(data).is_a?(Hash)

        File.binwrite(self.class.schema_copy(paths), data)
      rescue JSON::ParserError
        raise Error, "#{SCHEMA_FILE} is not JSON"
      end

      def read_plain(path)
        return nil unless File.lstat(path).file?

        File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
          data = f.read(SCHEMA_BYTES + 1).to_s
          data.bytesize > SCHEMA_BYTES ? nil : data
        end
      rescue SystemCallError
        nil
      end
    end
  end
end
