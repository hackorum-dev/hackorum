class BotGuard
  EXEMPT = %r{\A/(?:api/|assets/|favicon|robots\.txt\z|(?:up|cable|metrics)(?:[/.]|\z))}
  CAP_EXEMPT = %r{\A/(?:auth/|(?:session|registration|verify|password)(?:[/.]|\z))}
  HTML = "text/html; charset=utf-8".freeze

  State = Data.define(:settings, :slots, :clusters)

  STATE_LOCK = Mutex.new

  class << self
    def state
      @state || STATE_LOCK.synchronize { @state ||= build_state(Settings.from_env) }
    end

    def reset!(settings = nil)
      STATE_LOCK.synchronize { @state = build_state(settings || Settings.from_env) }
    end

    def ip_bucket(ip)
      addr = IPAddr.new(ip).native
      addr.ipv6? ? addr.mask(64).to_s : addr.to_s
    rescue ArgumentError
      ip
    end

    def page(name)
      (@pages ||= {})[name] ||= File.read(Rails.public_path.join(name)).freeze
    end

    private

    def build_state(settings)
      State.new(settings:, slots: Slots.new(settings), clusters: UaClusters.new(settings))
    end
  end

  def initialize(app)
    @app = app
  end

  def call(env)
    state = nil
    verdict = begin
      state = self.class.state
      admit(env, state)
    rescue StandardError => e
      Rails.logger.error("bot_guard error #{e.class}: #{e.message}")
      :pass
    end
    return verdict if verdict.is_a?(Array)
    return @app.call(env) if verdict == :pass || verdict == :member

    serve_with_slot(env, state.slots, verdict)
  end

  private

  # rack response, :pass (no slot) or a slot token; must not call the app
  def admit(env, state)
    settings = state.settings
    return :pass if settings.mode == :off || EXEMPT.match?(env["PATH_INFO"].to_s)

    request = ActionDispatch::Request.new(env)
    now = Time.current
    ua = request.user_agent.to_s
    info = UaInfo.new(ua, settings.min_versions)
    visitor = VisitorCookie.read(request.cookie_jar, now)
    # set up front so shed and 406 answers carry it too
    VisitorCookie.issue(request.cookie_jar, now) unless visitor

    if info.unsupported?(request)
      if settings.mode == :on
        log("shed", request, ua, reason: "unsupported")
        Metrics.shed("unsupported")
        return [ 406, { "content-type" => HTML }, [ self.class.page("406-unsupported-browser.html") ] ]
      end
      log("would_shed", request, ua, reason: "unsupported")
    end

    tier, low = classify(state, request, ua, info, visitor, now)
    env["hackorum.bot_guard.tier"] = tier
    env["hackorum.bot_guard.low"] = low
    env["hackorum.bot_guard.visitor_id"] = visitor&.first
    env["hackorum.bot_guard.crawler"] = info.crawler_family
    Metrics.request(tier)

    # login paths skip the untrusted caps but not the member reserve
    if CAP_EXEMPT.match?(request.path) && tier != :member
      token, reason = state.slots.acquire_with_reason(:regular, low: false)
    else
      token, reason = state.slots.acquire_with_reason(tier, low: low)
    end
    return token if token

    if settings.mode == :on
      log("shed", request, ua, reason:, tier:)
      Metrics.shed(reason, tier:)
      return [ 503, { "content-type" => HTML, "retry-after" => "5" }, [ self.class.page("503-busy.html") ] ]
    end
    log("would_shed", request, ua, reason:, tier:)
    :pass
  end

  # the slot is released once: by the body proxy, or here if the app raised
  def serve_with_slot(env, slots, token)
    proxied = false
    status, headers, body = @app.call(env)
    body = Rack::BodyProxy.new(body) { slots.release(token) }
    proxied = true
    [ status, headers, body ]
  ensure
    slots.release(token) unless proxied
  end

  def classify(state, request, ua, info, visitor, now)
    if request.session[:user_id].present?
      user = User.from_session(request.session)
      request.env["hackorum.bot_guard.user"] = user
      return [ :member, false ] if user
    end

    crawler = info.crawler_family
    aged = visitor && now - visitor.last > state.settings.trust_after
    tier = aged && crawler.nil? ? :regular : :untrusted
    observe(state, request, ua, now) if tier == :untrusted

    flagged = state.settings.cluster_mode == :on && state.clusters.flagged?(ua, now)
    tier = :untrusted if flagged
    low = tier == :untrusted && (crawler.present? || flagged || info.outdated?)
    [ tier, low ]
  end

  def observe(state, request, ua, now)
    return if state.settings.cluster_mode == :off
    return unless state.clusters.observe(ua, self.class.ip_bucket(request.remote_ip), now)

    Metrics.flag
    Rails.logger.info("bot_guard #{state.settings.cluster_mode == :on ? 'flagged' : 'would_flag'} ua=#{ua.inspect}")
  end

  def log(event, request, ua, reason:, tier: nil)
    tier_field = " tier=#{tier}" if tier
    Rails.logger.info(
      "bot_guard #{event} reason=#{reason}#{tier_field} path=#{request.path} ua=#{ua.inspect} ip=#{self.class.ip_bucket(request.remote_ip)}"
    )
  end
end
