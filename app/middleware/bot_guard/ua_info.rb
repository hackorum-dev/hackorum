require "useragent"

class BotGuard
  class UaInfo
    MAX_BYTES = 512
    BOT_TOKEN = /([a-z0-9._-]*(?:bot|crawler|spider|slurp))/i
    CLIENT_TOKEN = /(curl|wget|python-requests|go-http-client|scrapy|httpx|aiohttp|node-fetch)/i
    BROWSERS = %w[chrome edge firefox safari].freeze

    def self.oversized?(ua)
      ua.to_s.bytesize > MAX_BYTES
    end

    def initialize(ua, min_versions)
      raw = ua.to_s
      @bytesize = raw.bytesize
      @oversized = @bytesize > MAX_BYTES
      @ua = @oversized ? nil : raw
      @min_versions = min_versions
    end

    def oversized?
      @oversized
    end

    def log_value
      @oversized ? "[oversized:#{@bytesize}B]" : @ua
    end

    def crawler_family
      return nil if @oversized
      return @crawler_family if defined?(@crawler_family)

      @crawler_family = (@ua[BOT_TOKEN, 1] || @ua[CLIENT_TOKEN, 1])&.downcase
    end

    def outdated?
      return false if @oversized || @ua.empty? || crawler_family

      parsed = UserAgent.parse(@ua)
      name = parsed.browser.to_s.downcase
      return false unless BROWSERS.include?(name)

      min = @min_versions[name]
      major = parsed.version.to_s.to_i
      return false if min.nil? || parsed.version.to_s.empty?

      major < min
    end

    def unsupported?(request)
      return false if @oversized || self.class.oversized?(request.user_agent)

      ActionController::AllowBrowser::BrowserBlocker.new(request, versions: :modern).blocked?
    end
  end
end
