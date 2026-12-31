# frozen_string_literal: true

require "json"
require "uri"

class CspReports
  REPORT_PATH = %r{\A/csp-reports/?\z}
  ENV_MATCHED = "hackorum.csp_reports.matched".freeze
  MAX_BODY_BYTES = 8192
  MAX_REPORTS_PER_REQUEST = 10
  MAX_FIELD_CHARS = 200
  MAX_DIRECTIVE_CHARS = 40
  MAX_LINE_COL = (1 << 31) - 1
  LOG_WINDOW_SECONDS = 60.0
  LOG_WINDOW_LIMIT = 60

  ALLOWED_CONTENT_TYPES = %w[
    application/csp-report
    application/reports+json
    application/json
  ].freeze

  SAFE_URI_TOKENS = %w[
    inline eval wasm-eval wasm-unsafe-eval self
    trusted-types-sink trusted-types-policy
    data blob about filesystem mediastream ws wss http https
  ].to_set.freeze

  METRIC_DIRECTIVES = %w[
    default-src script-src script-src-elem script-src-attr
    style-src style-src-elem style-src-attr
    img-src font-src connect-src worker-src
    frame-src frame-ancestors form-action base-uri object-src
  ].to_set.freeze

  DISPOSITIONS = %w[report enforce].freeze
  DIRECTIVE_REGEX = /\A[a-z0-9-]+\z/
  SCHEME_REGEX = /\A[a-z][a-z0-9+.-]*\z/i
  NON_HTTP_SCHEME_PREFIX = /\A([a-z][a-z0-9+.-]*):/i
  CONTROL_CHARS = /[\x00-\x1f\x7f]/
  INVALID_URI = "<invalid-uri>".freeze
  NO_STORE = { "cache-control" => "no-store" }.freeze

  class SessionSkip
    def initialize(app)
      @app = app
    end

    def call(env)
      matched = CspReports.match?(env["PATH_INFO"])
      env[CspReports::ENV_MATCHED] = matched
      if matched
        (env["rack.session.options"] ||= {})[:skip] = true
      end
      @app.call(env)
    end
  end

  class LogLimiter
    def initialize(limit: LOG_WINDOW_LIMIT, window: LOG_WINDOW_SECONDS, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @limit = limit
      @window = window
      @clock = clock
      @mutex = Mutex.new
      @window_start = nil
      @logged = 0
      @suppressed = 0
    end

    def take
      @mutex.synchronize do
        now = @clock.call
        prev_suppressed = 0
        if @window_start.nil? || (now - @window_start) >= @window
          prev_suppressed = @suppressed
          @window_start = now
          @logged = 0
          @suppressed = 0
        end

        if @logged < @limit
          @logged += 1
          [ true, prev_suppressed ]
        else
          @suppressed += 1
          [ false, prev_suppressed ]
        end
      end
    end
  end

  class << self
    def match?(path)
      REPORT_PATH.match?(path.to_s.b)
    end

    def log_limiter
      @log_limiter ||= LogLimiter.new
    end

    def reset_log_limiter!(limiter = nil)
      @log_limiter = limiter || LogLimiter.new
    end

    def metric_directive(directive)
      METRIC_DIRECTIVES.include?(directive) ? directive : "other"
    end

    def metric_disposition(disposition)
      DISPOSITIONS.include?(disposition) ? disposition : "other"
    end

    def record_metric(directive:, disposition:)
      return unless Hackorum::Metrics.enabled?

      Yabeda.hackorum.csp_reports_total.increment(
        directive: metric_directive(directive),
        disposition: metric_disposition(disposition)
      )
    end
  end

  def initialize(app)
    @app = app
  end

  def call(env)
    matched = env.fetch(ENV_MATCHED) { self.class.match?(env["PATH_INFO"]) }
    return @app.call(env) unless matched
    return [ 405, { "allow" => "POST", "cache-control" => "no-store" }, [] ] unless env["REQUEST_METHOD"] == "POST"

    media_type = env["CONTENT_TYPE"].to_s.split(";", 2).first.to_s.strip.downcase
    return [ 415, NO_STORE.dup, [] ] unless ALLOWED_CONTENT_TYPES.include?(media_type)

    raw = read_bounded(env["rack.input"])
    return [ 413, NO_STORE.dup, [] ] if raw.bytesize > MAX_BODY_BYTES

    body = raw.dup.force_encoding(Encoding::UTF_8)
    return [ 400, NO_STORE.dup, [] ] unless body.valid_encoding?

    reports = parse_reports(body)
    return [ 400, NO_STORE.dup, [] ] if reports.nil?

    reports.each { |report| process_report(report) }
    [ 204, NO_STORE.dup, [] ]
  end

  private

  def read_bounded(input)
    return "".b unless input

    buf = "".b
    remaining = MAX_BODY_BYTES + 1
    while remaining > 0
      chunk = input.read(remaining)
      break if chunk.nil? || chunk.empty?

      buf << chunk.b
      remaining -= chunk.bytesize
    end
    buf
  end

  def parse_reports(body)
    parsed = JSON.parse(body, allow_comments: false)
    case parsed
    when Hash
      report = parsed["csp-report"]
      return nil unless report.is_a?(Hash)

      [ report ]
    when Array
      return nil if parsed.empty?

      reports = []
      parsed.each do |item|
        return nil unless item.is_a?(Hash) && item["type"].is_a?(String)
        next unless item["type"] == "csp-violation"
        return nil unless item["body"].is_a?(Hash)

        reports << item["body"] if reports.size < MAX_REPORTS_PER_REQUEST
      end
      reports
    else
      nil
    end
  rescue JSON::ParserError
    nil
  end

  def process_report(report)
    disposition = extract_disposition(report)
    directive = extract_directive(report)
    self.class.record_metric(directive: directive, disposition: disposition)

    should_log, prev_suppressed = self.class.log_limiter.take
    if prev_suppressed.positive?
      Rails.logger.warn("csp_violation_suppressed count=#{prev_suppressed} window_s=#{LOG_WINDOW_SECONDS.to_i}")
    end
    return unless should_log

    fields = [
      "disposition=#{disposition}",
      "directive=#{directive}"
    ]
    if (doc = sanitize_uri(fetch_field(report, "document-uri", "documentURL")))
      fields << "document_uri=#{doc}"
    end
    if (blocked = sanitize_uri(fetch_field(report, "blocked-uri", "blockedURL")))
      fields << "blocked_uri=#{blocked}"
    end
    if (source = sanitize_uri(fetch_field(report, "source-file", "sourceFile")))
      fields << "source_file=#{source}"
    end
    if (line = extract_non_negative_int(report, "line-number", "lineNumber"))
      fields << "line=#{line}"
    end
    if (col = extract_non_negative_int(report, "column-number", "columnNumber"))
      fields << "col=#{col}"
    end

    Rails.logger.warn("csp_violation #{fields.join(' ')}")
  end

  def fetch_field(report, *keys)
    keys.each do |key|
      return report[key] if report.key?(key)
    end
    nil
  end

  def extract_disposition(report)
    raw = report["disposition"]
    raw.is_a?(String) && DISPOSITIONS.include?(raw) ? raw : "unknown"
  end

  def extract_directive(report)
    raw = report["effective-directive"]
    raw = report["effectiveDirective"] unless raw.is_a?(String) && !raw.strip.empty?
    if !raw.is_a?(String) || raw.strip.empty?
      violated = report["violated-directive"]
      violated = report["violatedDirective"] unless violated.is_a?(String) && !violated.strip.empty?
      raw = violated.is_a?(String) ? violated.strip.split(/\s+/, 2).first : nil
    end
    return "unknown" unless raw.is_a?(String)

    normalized = raw.gsub(CONTROL_CHARS, "").strip.downcase
    return "unknown" if normalized.empty? || normalized.length > MAX_DIRECTIVE_CHARS || !normalized.match?(DIRECTIVE_REGEX)

    normalized
  end

  def sanitize_uri(raw)
    return nil unless raw.is_a?(String)

    cleaned = raw.gsub(CONTROL_CHARS, "").strip
    return nil if cleaned.empty?

    lower = cleaned.downcase
    return lower if SAFE_URI_TOKENS.include?(lower)

    sanitized = begin
      uri = URI.parse(cleaned)
      if uri.is_a?(URI::HTTP) && uri.host.present?
        port = uri.port && uri.port != uri.default_port ? ":#{uri.port}" : ""
        "#{uri.scheme.downcase}://#{uri.host.downcase}#{port}#{uri.path}"
      elsif uri.scheme.present? && uri.scheme.match?(SCHEME_REGEX) && !%w[http https].include?(uri.scheme.downcase)
        uri.scheme.downcase
      else
        INVALID_URI
      end
    rescue URI::InvalidURIError
      if (match = NON_HTTP_SCHEME_PREFIX.match(cleaned)) && !%w[http https].include?(match[1].downcase)
        match[1].downcase
      else
        INVALID_URI
      end
    end

    sanitized.gsub(CONTROL_CHARS, "").slice(0, MAX_FIELD_CHARS)
  end

  def extract_non_negative_int(report, *keys)
    val = fetch_field(report, *keys)
    val if val.is_a?(Integer) && val >= 0 && val <= MAX_LINE_COL
  end
end
