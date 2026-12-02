require "fileutils"
require "json"

module Triage
  module Processor
    class AgyHome
      NoLogin = Class.new(Processor::NoLogin)
      Invalid = Class.new(StandardError)

      TOKEN = ".gemini/antigravity-cli/antigravity-oauth-token".freeze
      SETTINGS = ".gemini/antigravity-cli/settings.json".freeze
      MAX_TOKEN_SIZE = 65_536
      SECRET = /\A[!-~]{20,4096}\z/

      attr_reader :root

      SETTINGS_PATH = Rails.root.join("config/triage/agy.settings.json").to_s

      def initialize(root:, settings: SETTINGS_PATH)
        @root = root.to_s
        @settings = settings.to_s
      end

      def master = File.join(root, "agy-home")

      def ensure_login!
        read_token(master)
        true
      rescue Invalid => e
        raise NoLogin, "agy login #{e.message}, run: task triage-login"
      end

      def build_job_home(dir)
        ensure_login!
        bytes, = read_token(master)
        FileUtils.rm_rf(dir)
        Dir.mkdir(dir, 0o700)
        Dir.mkdir(File.join(dir, ".gemini"), 0o700)
        Dir.mkdir(File.join(dir, ".gemini", "antigravity-cli"), 0o700)
        write_new(File.join(dir, TOKEN), bytes)
        write_new(File.join(dir, SETTINGS), File.binread(@settings))
        dir
      end

      def secrets(dir = nil)
        bases = [ master ]
        bases << dir if dir
        bases.flat_map do |base|
          _, data = read_token(base)
          values(data)
        rescue Invalid
          []
        end.uniq
      end

      def renew_job_token(dir)
        bytes, = read_token(master)
        raise Invalid, "job home is not a real directory" unless File.lstat(dir).directory?

        check_dir(File.join(dir, ".gemini"))
        check_dir(File.join(dir, ".gemini", "antigravity-cli"))
        path = File.join(dir, TOKEN)
        FileUtils.rm_rf(path)
        write_new(path, bytes)
        true
      rescue Invalid, SystemCallError, IOError
        false
      end

      # agy keeps a conversation in the job's home, which goes with the job
      def forget_conversation(_conversation_id) = []

      private

      def values(data)
        token = data["token"]
        %w[access_token refresh_token].filter_map do |key|
          value = token[key]
          value if value.is_a?(String) && value.ascii_only? && value.match?(SECRET)
        end
      end

      def read_token(base)
        check_dir(File.join(base, ".gemini"))
        check_dir(File.join(base, ".gemini", "antigravity-cli"))
        path = File.join(base, TOKEN)
        stat = File.lstat(path)
        raise Invalid, "token is not a regular file" unless stat.file?
        raise Invalid, "token is too large" if stat.size > MAX_TOKEN_SIZE

        bytes = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
          raise Invalid, "token is not a regular file" unless f.stat.file?

          f.read(MAX_TOKEN_SIZE + 1).to_s
        end
        raise Invalid, "token is too large" if bytes.bytesize > MAX_TOKEN_SIZE

        [ bytes, parse(bytes) ]
      rescue Errno::ENOENT
        raise Invalid, "token is missing"
      rescue SystemCallError
        raise Invalid, "token is unreadable"
      end

      def check_dir(path)
        raise Invalid, "directory is not a real directory" unless File.lstat(path).directory?
      end

      def parse(bytes)
        data = begin
          raise EncodingError unless bytes.dup.force_encoding(Encoding::UTF_8).valid_encoding?

          JSON.parse(bytes)
        rescue StandardError
          raise Invalid, "token is not valid JSON"
        end
        token = data.is_a?(Hash) ? data["token"] : nil
        raise Invalid, "token is not valid JSON" unless token.is_a?(Hash)
        raise Invalid, "token has no refresh token" unless filled?(token["refresh_token"])
        raise Invalid, "token has no access token" unless filled?(token["access_token"])

        data
      end

      def filled?(value) = value.is_a?(String) && !value.empty?

      def write_new(path, content)
        File.open(path, File::CREAT | File::EXCL | File::WRONLY | File::NOFOLLOW, 0o600, binmode: true) do |f|
          f.write(content)
        end
      end
    end
  end
end
