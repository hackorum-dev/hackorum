require "useragent"

class BotGuard
  class UaInfo
    BOT_TOKEN = /([a-z0-9._-]*(?:bot|crawler|spider|slurp))/i
    CLIENT_TOKEN = /(curl|wget|python-requests|go-http-client|scrapy|httpx|aiohttp|node-fetch)/i
    BROWSERS = %w[chrome edge firefox safari].freeze

    def initialize(ua, min_versions)
      @ua = ua.to_s
      @min_versions = min_versions
    end

    def crawler_family
      return @crawler_family if defined?(@crawler_family)

      @crawler_family = (@ua[BOT_TOKEN, 1] || @ua[CLIENT_TOKEN, 1])&.downcase
    end

    def outdated?
      return false if @ua.empty? || crawler_family

      parsed = UserAgent.parse(@ua)
      name = parsed.browser.to_s.downcase
      return false unless BROWSERS.include?(name)

      min = @min_versions[name]
      major = parsed.version.to_s.to_i
      return false if min.nil? || parsed.version.to_s.empty?

      major < min
    end

    def unsupported?(request)
      ActionController::AllowBrowser::BrowserBlocker.new(request, versions: :modern).blocked?
    end
  end
end
