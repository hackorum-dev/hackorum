class BotGuard
  EXEMPT = Regexp.union(
    %r{\A/(?:api/|assets/|hk/|favicon|robots\.txt\z|(?:up|cable|metrics)(?:[/.]|\z))},
    CspReports::REPORT_PATH
  )
  CAP_EXEMPT = %r{\A/(?:auth/|(?:session|registration|verify|password)(?:[/.]|\z))}
  HTML = "text/html; charset=utf-8".freeze

  State = Data.define(:settings, :slots, :clusters, :verify_clusters)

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

    def check_script
      @check_script ||= File.read(File.expand_path("bot_guard/check.js", __dir__)).freeze
    end

    def busy_page(kind, reload: true)
      (@busy_pages ||= {})[[ kind, reload ]] ||= begin
        tag = %(<script data-hk-mode="#{kind}"#{' data-hk-reload="false"' unless reload}>#{check_script}</script>)
        page("503-busy.html").sub("<!-- hk-script -->") { tag }.freeze
      end
    end

    private

    def build_state(settings)
      State.new(
        settings:,
        slots: Slots.new(settings),
        clusters: UaClusters.new(window: settings.cluster_window, ips: settings.cluster_ips, flag_for: settings.flag_for),
        verify_clusters: UaClusters.new(
          window: settings.cluster_window, ips: settings.verify_ua_ips, flag_for: settings.flag_for,
          hits: settings.verify_ua_max, unflag_event: "verify_unflagged"
        )
      )
    end
  end

  def initialize(app)
    @app = app
  end

  def call(env)
    # A late check must not renew the pre-login session. Rack::Attack collapses slashes downstream.
    env["rack.session.options"][:skip] = true if %r{\A/+hk/}.match?(env["PATH_INFO"])

    state = nil
    verdict = begin
      state = self.class.state
      admit(env, state)
    rescue StandardError => e
      raise if WebDatabaseBudget.current&.expired
      Rails.logger.error("bot_guard error #{e.class}: #{e.message}")
      :pass
    end
    return verdict if verdict.is_a?(Array) && verdict.first.is_a?(Integer)
    return @app.call(env) if verdict == :pass || verdict == :member

    serve_with_slot(env, state.slots, verdict)
  end

  private

  # rack response, :pass (no slot) or a slot token (may be an Array); must not call the app
  def admit(env, state)
    settings = state.settings
    return :pass if settings.mode == :off || EXEMPT.match?(env["PATH_INFO"].to_s)

    request = ActionDispatch::Request.new(env)
    now = Time.current
    ua = request.user_agent.to_s
    info = UaInfo.new(ua, settings.min_versions)
    # set up front so shed and 406 answers carry it too
    visitor = VisitorCookie.read(request.cookie_jar, now) || VisitorCookie.issue(request.cookie_jar, now)
    verified = !info.oversized? && visitor.verified?(now, settings.verify_ttl)

    if info.unsupported?(request)
      if settings.mode == :on
        log("shed", request, info.log_value, visitor, verified, reason: "unsupported")
        Metrics.shed("unsupported")
        return [ 406, { "content-type" => HTML, CspPolicy.header_name => CspPolicy.static_policy }, [ self.class.page("406-unsupported-browser.html") ] ]
      end
      log("would_shed", request, info.log_value, visitor, verified, reason: "unsupported")
    end

    tier, low = classify(state, request, ua, info, verified, now)
    env["hackorum.bot_guard.tier"] = tier
    env["hackorum.bot_guard.low"] = low
    env["hackorum.bot_guard.visitor_id"] = visitor.id
    env["hackorum.bot_guard.crawler"] = info.crawler_family
    Metrics.request(tier)

    # login paths skip the untrusted caps but not the member reserve
    if CAP_EXEMPT.match?(request.path) && tier != :member
      token, reason = state.slots.acquire_with_reason(:regular, low: false)
    else
      token, reason = state.slots.acquire_with_reason(tier, low:, visitor: (visitor.id if tier == :regular))
    end
    return token if token

    if settings.mode == :on
      log("shed", request, info.log_value, visitor, verified, reason:, tier:)
      Metrics.shed(reason, tier:)
      page = self.class.busy_page(env["hackorum.bot_guard.check"] ? :check : :wait, reload: request.get? || request.head?)
      return [ 503, { "content-type" => HTML, "retry-after" => "5", CspPolicy.header_name => CspPolicy.busy_policy }, [ page ] ]
    end
    log("would_shed", request, info.log_value, visitor, verified, reason:, tier:)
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

  def classify(state, request, ua, info, verified, now)
    if request.session[:user_id].present?
      user = User.from_session(request.session)
      request.env["hackorum.bot_guard.user"] = user
      return [ :member, false ] if user
    end

    request.env["hackorum.bot_guard.verified"] = verified
    return [ :untrusted, true ] if info.oversized?

    crawler = info.crawler_family
    return [ :regular, false ] if verified && crawler.nil?

    request.env["hackorum.bot_guard.check"] = true unless crawler
    observe(state, request, ua, now)
    flagged = state.settings.cluster_mode == :on && state.clusters.flagged?(ua, now)
    [ :untrusted, crawler.present? || flagged || info.outdated? ]
  end

  def observe(state, request, ua, now)
    return if state.settings.cluster_mode == :off
    return unless state.clusters.observe(ua, self.class.ip_bucket(request.remote_ip), now)

    Metrics.flag
    Rails.logger.info("bot_guard #{state.settings.cluster_mode == :on ? 'flagged' : 'would_flag'} ua=#{ua.inspect}")
  end

  def log(event, request, ua, visitor, verified, reason:, tier: nil)
    tier_field = " tier=#{tier}" if tier
    Rails.logger.info(
      "bot_guard #{event} reason=#{reason}#{tier_field} path=#{request.path} ua=#{ua.inspect} " \
      "ip=#{self.class.ip_bucket(request.remote_ip)} visitor=#{visitor.id} verified=#{verified}"
    )
  end
end
