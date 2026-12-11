require "json"

module Triage
  module Processor
    class JobState
      RESUMABLE = %w[agent verify upload].freeze
      DEFAULTS = {
        "topic_id" => nil, "run_id" => nil, "server_run_id" => nil, "prompt_version" => nil, "stage" => "agent",
        "conversation_id" => nil, "runner" => nil,
        "turn" => 0, "agent_seconds" => 0.0, "correction_seconds" => 0.0, "verify_seconds" => 0.0, "parks" => 0,
        "retry_turns_used" => 0, "unknown_failures" => 0, "sandbox_stops" => 0, "usage" => nil, "pending_message" => nil,
        "parked_reason" => nil, "commands" => 0
      }.freeze
      # a state saved before the runner was recorded comes from agy, which is gone: no runner continues its
      # conversation
      LEGACY_RUNNER = "agy".freeze

      def self.fresh(paths, claim)
        new(paths, { "topic_id" => claim.topic_id, "run_id" => claim.run_id, "server_run_id" => claim.run_id,
                     "prompt_version" => claim.prompt_version })
      end

      def self.read(paths)
        data = JSON.parse(File.read(paths.state))
        data.is_a?(Hash) ? new(paths, data) : nil
      rescue SystemCallError, IOError, JSON::ParserError
        nil
      end

      def initialize(paths, data)
        @paths = paths
        @data = DEFAULTS.merge(data.slice(*DEFAULTS.keys))
      end

      def [](key) = @data.fetch(key)

      def []=(key, value)
        raise ArgumentError, "unknown state field #{key}" unless @data.key?(key)

        @data[key] = value
      end

      def resumable? = RESUMABLE.include?(@data["stage"])

      def runner = @data["runner"] || LEGACY_RUNNER

      def to_h = @data.dup

      def save
        tmp = "#{@paths.state}.tmp"
        File.open(tmp, "w") do |f|
          f.write(JSON.pretty_generate(@data))
          f.fsync
        end
        File.rename(tmp, @paths.state)
      end
    end
  end
end
