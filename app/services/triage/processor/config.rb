require "yaml"

module Triage
  module Processor
    class Config
      Error = Class.new(StandardError)

      DEFAULT_PATH = Rails.root.join("config/triage/processor.yml").to_s
      RUNNERS = %w[codex agy claude].freeze
      RUNNER_ENV = "TRIAGE_RUNNER".freeze
      ACCESS_PROGRAM_ENV = "TRIAGE_CODEX_ACCESS_PROGRAM".freeze
      ACCESS_PROGRAMS = %w[standard daybreak_blue daybreak_red].freeze

      COUNT = ->(v) { v.is_a?(Integer) && v > 0 }
      COUNT_OR_ZERO = ->(v) { v.is_a?(Integer) && v >= 0 }
      OVERRIDABLE = %i[runner effort model turn_timeout_s on_limit concurrency].freeze
      FRACTION = ->(v) { v.is_a?(Numeric) && v >= 0 && v <= 1 }
      STRING = ->(v) { v.is_a?(String) && !v.empty? }
      EFFORT = ->(v) { %w[low medium high].include?(v) }
      LIMITS = ->(v) { v.is_a?(Hash) && v.keys.sort == %w[bisect_steps build_timeout_s custom_builds] && v.values.all?(&COUNT) }
      HOSTS = ->(v) { v.is_a?(Array) && v.all? { |h| h.is_a?(String) && h.match?(%r{\A[^\s/]+\z}) } }
      BOOLEAN = ->(v) { v == true || v == false }
      ARGS = ->(v) { v.is_a?(Array) && v.all? { |a| a.is_a?(String) && !a.empty? && !a.match?(/[\n\0]/) } }
      PATTERN_KINDS = %w[auth capacity sandbox usage_limit].freeze
      OPTIONAL_PATTERN_KINDS = %w[refused].freeze
      PATTERNS = lambda do |v|
        v.is_a?(Hash) && (PATTERN_KINDS - v.keys).empty? && (v.keys - PATTERN_KINDS - OPTIONAL_PATTERN_KINDS).empty? &&
          v.values.all? { |l| l.is_a?(Array) && l.any? && l.all?(&STRING) }
      end
      NEVER = /(?!)/
      SECTION = ->(v) { v.is_a?(Hash) }

      SECTIONS = {
        "codex" => {
          model: STRING, effort: EFFORT, allow_hosts: HOSTS, min_5h: FRACTION, min_weekly: FRACTION, patterns: PATTERNS,
          access_program: ->(v) { v.nil? || ACCESS_PROGRAMS.include?(v) }
        },
        "agy" => {
          model_prefix: STRING, model: STRING, effort: EFFORT, allow_hosts: HOSTS, skip_permissions: BOOLEAN,
          quota_5h: STRING, quota_weekly: STRING, min_5h: FRACTION, min_weekly: FRACTION, patterns: PATTERNS
        },
        "claude" => {
          model: STRING, effort: EFFORT, allow_hosts: HOSTS, min_5h: FRACTION, min_weekly: FRACTION, patterns: PATTERNS
        }
      }.freeze
      # agy's model is <model_prefix>-<effort> unless one is given
      OPTIONAL = { "agy" => %i[model], "codex" => %i[access_program] }.freeze
      SECTION_KEYS = SECTIONS.values.flat_map(&:keys).uniq.freeze

      CHECKS = {
        runner: ->(v) { RUNNERS.include?(v) }, codex: SECTION, agy: SECTION, claude: SECTION,
        turn_timeout_s: COUNT, retry_turns: COUNT_OR_ZERO, retry_timeout_s: COUNT,
        heartbeat_s: COUNT, limit_retry_s: COUNT,
        on_limit: ->(v) { %w[wait stop].include?(v) },
        patch_remote: STRING, sandbox_preflight: BOOLEAN,
        agent_container_args: ARGS,
        keep_jobs: BOOLEAN, min_free_gb: COUNT_OR_ZERO, parked_keep_s: COUNT,
        limits: LIMITS, verify_limits: LIMITS,
        matrix_timeout_s: COUNT, points_timeout_s: COUNT, bisect_timeout_s: COUNT,
        verify_bisect: BOOLEAN,
        max_log_files: COUNT, concurrency: COUNT
      }.freeze

      attr_reader(*CHECKS.keys)

      # TRIAGE_RUNNER is a runner override too; a runner given in overrides wins
      def self.load(path = DEFAULT_PATH, overrides = {})
        data = YAML.safe_load_file(path)
        raise Error, "#{path}: not a map" unless data.is_a?(Hash) && data.keys.all?(String)
        overrides = overrides.transform_keys(&:to_sym)
        overrides.each_key do |key|
          raise Error, "unknown override #{key}" unless OVERRIDABLE.include?(key)
        end
        changes = overrides.compact
        changes = env_runner.merge(changes) unless changes.key?(:runner)
        new(apply(env_access_program(data).transform_keys(&:to_sym), changes))
      rescue Psych::Exception, SystemCallError => e
        raise Error, "#{path}: #{e.message}"
      end

      def self.env_runner
        value = ENV[RUNNER_ENV].to_s
        return {} if value.empty?
        raise Error, "#{RUNNER_ENV}: invalid value for runner: #{value.inspect}" unless RUNNERS.include?(value)

        { runner: value }
      end
      private_class_method :env_runner

      # the cyber access program belongs to the codex login's account, so it can come from the host's env
      def self.env_access_program(data)
        value = ENV[ACCESS_PROGRAM_ENV].to_s
        return data if value.empty?
        raise Error, "#{ACCESS_PROGRAM_ENV}: invalid value: #{value.inspect}" unless ACCESS_PROGRAMS.include?(value)
        return data unless data["codex"].is_a?(Hash)

        data.merge("codex" => data["codex"].merge("access_program" => value))
      end
      private_class_method :env_access_program

      # a change to a runner's setting goes to the section of the runner that is active after the changes
      def self.apply(values, changes)
        changes = changes.transform_keys(&:to_sym)
        own, shared = changes.except(:runner).partition { |key, _| SECTION_KEYS.include?(key) }.map(&:to_h)
        values = values.merge(changes.slice(:runner)).merge(shared)
        runner = values[:runner]
        section = values[runner.to_sym] if RUNNERS.include?(runner)
        # initialize reports a bad runner or section
        return values if own.empty? || !section.is_a?(Hash)

        values.merge(runner.to_sym => section.transform_keys(&:to_s).merge(own.transform_keys(&:to_s)))
      end

      def initialize(values)
        values.each do |key, value|
          check = CHECKS[key] or raise Error, "unknown setting #{key}"
          raise Error, "invalid value for #{key}: #{value.inspect}" unless check.(value)
        end
        (CHECKS.keys - values.keys).each { |key| raise Error, "missing setting #{key}" }
        values = values.merge(RUNNERS.to_h { |name| [ name.to_sym, checked_section(name, values[name.to_sym]) ] })
        values.each { |key, value| instance_variable_set(:"@#{key}", deep_freeze(value)) }
        freeze
      end

      def model = active["model"] || "#{model_prefix}-#{effort}"
      def effort = active["effort"]
      def allow_hosts = active["allow_hosts"]
      def min_5h = active["min_5h"]
      def min_weekly = active["min_weekly"]
      def patterns = active["patterns"]
      def skip_permissions = active.fetch("skip_permissions", false)
      def access_program = runner == "codex" ? codex["access_program"] : nil

      # agy's own settings, whatever the runner
      def model_prefix = agy["model_prefix"]
      def quota_5h = agy["quota_5h"]
      def quota_weekly = agy["quota_weekly"]

      def allow
        allow_hosts.map { |h| h.include?(":") ? h : "#{h}:443" }.uniq
      end

      def merge(changes)
        self.class.new(self.class.apply(CHECKS.keys.to_h { |key| [ key, public_send(key) ] }, changes))
      end

      def pattern(kind)
        return NEVER if OPTIONAL_PATTERN_KINDS.include?(kind.to_s) && !patterns.key?(kind.to_s)

        list = patterns.fetch(kind.to_s)
        Regexp.new(Regexp.union(list).source, Regexp::IGNORECASE)
      end

      private

      def active = public_send(runner)

      def checked_section(name, raw)
        section = raw.transform_keys(&:to_s)
        checks = SECTIONS.fetch(name)
        section.each do |key, value|
          check = checks[key.to_sym] or raise Error, "#{name}: unknown setting #{key}"
          raise Error, "#{name}: invalid value for #{key}: #{value.inspect}" unless check.(value)
        end
        missing = checks.keys - OPTIONAL.fetch(name, []) - section.keys.map(&:to_sym)
        missing.each { |key| raise Error, "#{name}: missing setting #{key}" }
        section
      end

      def deep_freeze(value)
        case value
        when Hash then value.each { |k, v| deep_freeze(k); deep_freeze(v) }
        when Array then value.each { |v| deep_freeze(v) }
        end
        value.freeze
      end
    end
  end
end
