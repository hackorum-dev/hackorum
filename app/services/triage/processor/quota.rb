require "fileutils"
require "json"
require "time"

module Triage
  module Processor
    class Quota
      Error = Class.new(StandardError)
      Bucket = Struct.new(:id, :remaining, :reset_at)

      MAX_OUTPUT = 1024 * 1024
      MAX_WAIT_S = 5 * 3600 + 600
      CMD = [ "agy", "-p", "/usage", "--output-format", "json", "--print-timeout", "60s" ].freeze

      def self.parse(text)
        data = parse_json(text)
        buckets = {}
        each_raw_bucket(data) do |raw|
          bucket = build(raw) or next
          current = buckets[bucket.id]
          buckets[bucket.id] = bucket if current.nil? || bucket.remaining < current.remaining
        end
        raise Error, "no quota buckets in the answer" if buckets.empty?

        buckets
      end

      def self.each_raw_bucket(data)
        command = data["command"]
        info = command["data"] if command.is_a?(Hash)
        groups = info["groups"] if info.is_a?(Hash)
        return unless groups.is_a?(Array)

        groups.each do |group|
          list = group["buckets"] if group.is_a?(Hash)
          list.each { |raw| yield raw } if list.is_a?(Array)
        end
      end

      def self.parse_json(text)
        data = JSON.parse(text)
        raise Error, "quota output is not a JSON object" unless data.is_a?(Hash)

        data
      rescue JSON::ParserError
        raise Error, "quota output is not JSON"
      end

      def self.build(raw)
        return unless raw.is_a?(Hash)

        id, fraction, reset = raw.values_at("id", "remaining_fraction", "reset_time")
        return unless id.is_a?(String) && fraction.is_a?(Numeric) && reset.is_a?(String)

        Bucket.new(id, fraction.to_f.clamp(0.0, 1.0), Time.iso8601(reset).utc)
      rescue ArgumentError
        nil
      end

      def initialize(config:, agy_box:, agy_home:, root:)
        @config = config
        @agy_box = agy_box
        @agy_home = agy_home
        @root = root.to_s
      end

      def read
        @agy_home.ensure_login!
        dir = File.join(@root, "ctl", "quota")
        FileUtils.mkdir_p(dir, mode: 0o700)
        File.chmod(0o700, dir)
        out = File.join(dir, "usage.json")
        err = File.join(dir, "stderr.txt")
        result = @agy_box.run(
          mode: :quota, cmd: CMD, home: @agy_home.master, name: "triage-quota", timeout: 120,
          out:, err:, proxy_dir: File.join(dir, "proxy")
        )
        raise Error, "quota check timed out" if result.timed_out
        raise Error, "quota check aborted" if result.aborted

        begin
          text = read_file(out)
          data = self.class.parse_json(text)
        rescue Error => e
          line = stderr_text(err).lines.map(&:strip).find { |l| !l.empty? }.to_s
          raise_if_auth(stderr_text(err))
          raise Error, [ "#{e.message} (exit #{result.exit_code.inspect})", line[0, 300] ].reject(&:empty?).join(": ")
        end
        check_status(data, err)
        self.class.parse(text)
      end

      def missing(buckets)
        [ @config.quota_5h, @config.quota_weekly ].reject { |id| buckets.key?(id) }
      end

      # each bucket that is reported is judged on its own; a missing one is not gated
      def decide(buckets, now: Time.now.utc)
        five = buckets[@config.quota_5h]
        weekly = buckets[@config.quota_weekly]
        if weekly && weekly.remaining < @config.min_weekly
          return [ :stop, "weekly limit: #{percent(weekly)}% left, resets #{weekly.reset_at.iso8601}" ]
        end
        if five && five.remaining < @config.min_5h
          at = five.reset_at > now ? [ five.reset_at + 60, now + MAX_WAIT_S ].min : now + @config.limit_retry_s
          return [ :wait, at, "5-hour limit: #{percent(five)}% left, resets #{five.reset_at.iso8601}" ]
        end

        [ :go ]
      end

      private

      def percent(bucket) = (bucket.remaining * 100).floor

      def read_file(path)
        stat = File.lstat(path)
        raise Error, "quota output is not a regular file" unless stat.file?
        raise Error, "quota output is too large" if stat.size > MAX_OUTPUT

        bytes = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
          raise Error, "quota output is not a regular file" unless f.stat.file?

          +f.read(MAX_OUTPUT + 1).to_s
        end
        raise Error, "quota output is too large" if bytes.bytesize > MAX_OUTPUT

        text = bytes.force_encoding(Encoding::UTF_8)
        raise Error, "quota output is not valid UTF-8" unless text.valid_encoding?

        text
      rescue SystemCallError
        raise Error, "quota output is missing or unreadable"
      end

      def check_status(data, err_path)
        return unless data["status"] == "ERROR"

        text = data["error"].is_a?(String) && !data["error"].empty? ? data["error"] : stderr_text(err_path)
        raise_if_auth(text)
        text = text.gsub(/\s+/, " ").strip[0, 300]
        raise Error, text.empty? ? "agy reported an error" : text
      end

      def raise_if_auth(text)
        raise AgyHome::NoLogin, "agy login rejected, run: task triage-login" if text.match?(@config.pattern(:auth))
      end

      def stderr_text(path)
        stat = File.lstat(path)
        return "" unless stat.file?

        File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) { |f| +f.read(4096).to_s }
          .force_encoding(Encoding::UTF_8).scrub
      rescue SystemCallError
        ""
      end
    end
  end
end
