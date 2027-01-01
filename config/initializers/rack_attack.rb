Rails.application.config.x.api_rate_limit.anonymous = Integer(ENV["API_RATE_LIMIT_ANONYMOUS"].presence || 60)
Rails.application.config.x.api_rate_limit.token = Integer(ENV["API_RATE_LIMIT_TOKEN"].presence || 600)

# per process: the effective limit scales with the number of web processes
Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new unless Rails.env.test?

class Rack::Attack
  PERIOD = 60

  def self.api_request?(req)
    ApiExceptionsApp::API_PATH.match?(req.path.b)
  end

  def self.api_token(req)
    Api::RequestToken.resolve(req.env).token if api_request?(req)
  end

  def self.ip_bucket(ip)
    BotGuard.ip_bucket(ip)
  end

  def self.remote_ip_bucket(req)
    ip_bucket((req.env["action_dispatch.remote_ip"] || req.ip).to_s)
  end

  # Rack::Attack normalizes slashes before matching. Rails also accepts one format suffix.
  LOGIN_POSTS = %r{\A/(?:session|registration|verify|password)(?:\.[^/.]+)?\z}

  throttle(ApiRateLimitHeaders::TOKEN_THROTTLE, limit: ->(_req) { Rails.configuration.x.api_rate_limit.token }, period: PERIOD) do |req|
    api_token(req)&.user_id
  end

  throttle(ApiRateLimitHeaders::IP_THROTTLE, limit: ->(_req) { Rails.configuration.x.api_rate_limit.anonymous }, period: PERIOD) do |req|
    next unless api_request?(req)
    next if api_token(req)

    remote_ip_bucket(req)
  end

  throttle("csp/ip", limit: 30, period: PERIOD) do |req|
    matched = req.env.fetch(CspReports::ENV_MATCHED) { CspReports.match?(req.path) }
    remote_ip_bucket(req) if matched
  end

  Rack::Attack.throttled_response_retry_after_header = true

  # limits and mode are read per request: settings can be swapped at runtime
  {
    "site/regular" => [ ->(s) { s.regular_rpm }, ->(req) { req.env["hackorum.bot_guard.tier"] == :regular && req.env["hackorum.bot_guard.visitor_id"] } ],
    "site/crawler" => [ ->(s) { s.crawler_rpm }, ->(req) { req.env["hackorum.bot_guard.tier"] != :member && req.env["hackorum.bot_guard.crawler"] && remote_ip_bucket(req) } ],
    "site/login" => [ ->(_s) { 10 }, ->(req) { req.post? && LOGIN_POSTS.match?(req.path.b) && req.env["hackorum.bot_guard.tier"] != :member && remote_ip_bucket(req) } ],
    "site/verify" => [ ->(_s) { 30 }, ->(req) { req.path.start_with?("/hk/") && remote_ip_bucket(req) } ]
  }.each do |name, (limit, discriminator)|
    throttle(name, limit: ->(_req) { limit.call(BotGuard.state.settings) }, period: PERIOD) do |req|
      discriminator.call(req) if BotGuard.state.settings.mode == :on
    end

    track(name, limit: ->(_req) { limit.call(BotGuard.state.settings) }, period: PERIOD) do |req|
      discriminator.call(req) if BotGuard.state.settings.mode == :log
    end
  end

  self.throttled_responder = lambda do |req|
    next Configuration::DEFAULT_THROTTLED_RESPONDER.call(req) unless api_request?(req)

    reset = ApiRateLimitHeaders.build(req.env["rack.attack.match_data"])["ratelimit-reset"]
    body = { error: { code: "rate_limited", message: "Rate limit exceeded, retry in #{reset}s" } }
    [ 429, { "content-type" => "application/json; charset=utf-8", "retry-after" => reset }, [ body.to_json ] ]
  end
end

ActiveSupport::Notifications.subscribe("throttle.rack_attack") do |_name, _start, _finish, _id, payload|
  req = payload[:request]
  matched = req.env["rack.attack.matched"]
  BotGuard::Metrics.shed(matched.delete_prefix("site/").prepend("rate_"), tier: req.env["hackorum.bot_guard.tier"]) if matched.start_with?("site/")
  Rails.logger.info(
    "rack_attack throttle=#{req.env['rack.attack.matched']} discriminator=#{req.env['rack.attack.match_discriminator']} path=#{req.path}"
  )
end

# site rules track in log mode; the track event only fires over the limit
ActiveSupport::Notifications.subscribe("track.rack_attack") do |_name, _start, _finish, _id, payload|
  req = payload[:request]
  matched = req.env["rack.attack.matched"].to_s
  data = req.env["rack.attack.match_data"]
  next unless matched.start_with?("site/") && data && data[:count] > data[:limit]

  Rails.logger.info(
    "bot_guard would_throttle rule=#{matched} discriminator=#{req.env['rack.attack.match_discriminator']} path=#{req.path}"
  )
end
