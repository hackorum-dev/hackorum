class BotGuard
  class CheckEndpoint
    PREFIX = "/hk/".freeze
    TEXT = { "content-type" => "text/plain; charset=utf-8", "cache-control" => "no-store" }.freeze
    ROUTES = { "/hk/challenge" => "GET", "/hk/verify" => "POST" }.freeze

    def initialize(app)
      @app = app
    end

    def call(env)
      path = env["PATH_INFO"].to_s
      return @app.call(env) unless path.start_with?(PREFIX)

      state = BotGuard.state
      method = ROUTES[path]
      return text(404, "Not Found") if state.settings.mode == :off || method.nil?
      return text(405, "Method Not Allowed", "allow" => method) unless env["REQUEST_METHOD"] == method

      request = ActionDispatch::Request.new(env)
      path == "/hk/challenge" ? challenge(request, state) : verify(request, state)
    end

    private

    def challenge(request, state)
      now = Time.current
      visitor = VisitorCookie.read(request.cookie_jar, now) || VisitorCookie.issue(request.cookie_jar, now)
      body = { challenge: Proof.challenge(visitor.id, now), bits: state.settings.pow_bits }.to_json
      [ 200, { "content-type" => "application/json; charset=utf-8", "cache-control" => "no-store" }, [ body ] ]
    end

    def verify(request, state)
      ua = request.user_agent.to_s
      return text(400, "Bad Request") if UaInfo.oversized?(ua)

      now = Time.current
      settings = state.settings
      visitor = VisitorCookie.read(request.cookie_jar, now)
      return text(400, "Bad Request") unless visitor

      clusters = state.verify_clusters
      return flagged if settings.verify_ua_mode == :on && clusters.flagged?(ua, now)

      params = request.POST
      unless Proof.valid?(visitor_id: visitor.id, challenge: params["challenge"], nonce: params["nonce"], bits: settings.pow_bits, now:)
        Metrics.verify("bad")
        return text(403, "Forbidden")
      end

      if settings.verify_ua_mode != :off && clusters.observe(ua, BotGuard.ip_bucket(request.remote_ip), now)
        Metrics.flag
        Rails.logger.info("bot_guard #{settings.verify_ua_mode == :on ? 'verify_flagged' : 'would_flag_verify'} ua=#{ua.inspect}")
      end
      return flagged if settings.verify_ua_mode == :on && clusters.flagged?(ua, now)

      VisitorCookie.write(request.cookie_jar, visitor.with(verified_at: now))
      Metrics.verify("ok")
      [ 204, { "cache-control" => "no-store" }, [] ]
    rescue ActionController::BadRequest
      text(400, "Bad Request")
    end

    def flagged
      Metrics.verify("flagged")
      text(429, "Too Many Requests")
    end

    def text(status, body, headers = {})
      [ status, TEXT.merge(headers), [ body ] ]
    end
  end
end
