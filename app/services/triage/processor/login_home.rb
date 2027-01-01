require "fileutils"

module Triage
  module Processor
    # the host dir an agent CLI keeps its login in, mounted into the agent container; a variant names the dir, the
    # login file, what in it is a credential and its secrets
    class LoginHome
      Invalid = Class.new(StandardError)

      MAX_LOGIN_BYTES = 65_536
      SECRET = /\A[!-~]{20,4096}\z/

      LOGIN_TASK = "task triage-login".freeze

      attr_reader :root

      def initialize(root:, login_task: LOGIN_TASK)
        @root = root.to_s
        @login_task = login_task
      end

      # created on first use; the real path, which is what the box mounts and the sandbox hides
      def path
        @path ||= begin
          dir = File.join(root, self.class::DIR)
          FileUtils.mkdir_p(root)
          begin
            Dir.mkdir(dir, 0o700) unless File.symlink?(dir) || File.exist?(dir)
          rescue Errno::EEXIST
            nil
          end
          File.realpath(dir)
        end
      end

      def ensure_login!
        login
        true
      rescue Invalid => e
        raise self.class::NoLogin, "#{self.class::RUNNER} login #{e.message}, run: #{@login_task}"
      end

      # the token values an upload must not hold
      def secrets
        secret_values(login).select { |v| v.is_a?(String) && v.ascii_only? && v.match?(SECRET) }.uniq
      rescue Invalid
        []
      end

      private

      def login
        file = self.class::LOGIN_FILE
        data = begin
          HostFile.read(File.join(path, file), cap: MAX_LOGIN_BYTES, json: true)
        rescue HostFile::Error => e
          raise Invalid, "#{file} #{e.message}"
        end
        raise Invalid, "#{file} is not valid JSON" unless data.is_a?(Hash)
        raise Invalid, "#{file} has no credentials" unless credentials?(data)

        data
      end

      def filled?(value) = value.is_a?(String) && !value.empty?

      def real_dir?(dir) = HostFile.real_dir?(dir)
    end
  end
end
