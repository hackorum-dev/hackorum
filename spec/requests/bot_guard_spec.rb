require "rails_helper"

RSpec.describe "Bot guard", type: :request do
  let(:chrome) { "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Safari/537.36" }
  let(:old_chrome) { "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/119.0.0.0 Safari/537.36" }
  let(:perplexity) { "Mozilla/5.0 AppleWebKit/537.36 (KHTML, like Gecko; compatible; PerplexityBot/1.0; +https://perplexity.ai/perplexitybot)" }

  def settings(env = {})
    BotGuard::Settings.from_env(env, max_threads: 5)
  end

  def slots = BotGuard.state.slots

  def fill(tier, count, low: false)
    count.times { expect(slots.acquire(tier, low: low)).to be_present }
  end

  def visitor_cookie
    response.headers["set-cookie"].to_s[/hk_v=[^;]+/]
  end

  def log_in
    user = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
    create(:alias, user: user, person: user.person, email: "me@example.com", verified_at: Time.current)
    post session_path, params: { email: "me@example.com", password: "oldsecret" }
    expect(response).to redirect_to(root_path)
    user
  end

  before { BotGuard.reset!(settings) }

  it "issues a visitor cookie to a new visitor" do
    get "/"

    expect(response).to have_http_status(:ok)
    expect(cookies["hk_v"]).to be_present
    expect(slots.counts.values).to all(eq(0))
  end

  it "sheds an untrusted visitor with the checking busy page when untrusted slots are full", :aggregate_failures do
    fill(:untrusted, 2)
    get "/"

    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["retry-after"]).to eq("5")
    expect(response.headers["content-type"]).to eq("text/html; charset=utf-8")
    expect(response.body).to include("busy")
    expect(response.body).to include('href="/session/new"')
    expect(cookies["hk_v"]).to be_present
    expect(response.body).to include('data-hk-mode="check"')
    expect(response.body).to include('id="hk-status"')
    expect(response.body).not_to include("data-hk-reload")
  end

  it "puts the check script on an unverified guest page" do
    get "/"

    expect(response.body).to include('data-hk-mode="page"')
    expect(response.body).to include("/hk/challenge")
  end

  it "leaves the check script off for verified guests and members" do
    verify_cookie!
    get "/"
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include("data-hk-mode")

    log_in
    get "/"
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include("data-hk-mode")
  end

  it "leaves the check script off for crawlers" do
    get "/", headers: { "User-Agent" => perplexity }

    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include("data-hk-mode")
  end

  it "serves a no-reload busy page to a shed POST" do
    fill(:untrusted, 2)
    fill(:regular, 2)
    post session_path, params: { email: "x@example.com", password: "nope" }

    expect(response).to have_http_status(:service_unavailable)
    expect(response.body).to include('data-hk-mode="check" data-hk-reload="false"')
  end

  it "serves the waiting busy page to a verified visitor" do
    verify_cookie!
    fill(:regular, 4)
    get "/"

    expect(response).to have_http_status(:service_unavailable)
    expect(response.body).to include('data-hk-mode="wait"')
  end

  it "tags a shed with the full pool and tier" do
    allow(BotGuard::Metrics).to receive(:shed).and_call_original
    fill(:untrusted, 2)
    get "/"
    fill(:regular, 2)
    post session_path, params: { email: "x@example.com", password: "nope" }

    expect(BotGuard::Metrics).to have_received(:shed).with("untrusted_cap", tier: :untrusted)
    expect(BotGuard::Metrics).to have_received(:shed).with("nonmember_cap", tier: :untrusted)
  end

  it "admits a turbo-frame burst" do
    fill(:untrusted, 1)
    get "/"

    expect(response).to have_http_status(:ok)
  end

  it "serves a verified visitor when untrusted slots are full" do
    get "/"
    verify_cookie!
    fill(:untrusted, 2)
    get "/"

    expect(response).to have_http_status(:ok)
  end

  it "no longer trusts an aged cookie" do
    get "/"
    travel 31.minutes
    fill(:untrusted, 2)
    get "/"

    expect(response).to have_http_status(:service_unavailable)
  end

  it "drops verification after the ttl" do
    verify_cookie!
    travel 7.days + 1.second
    fill(:untrusted, 2)
    get "/"

    expect(response).to have_http_status(:service_unavailable)
  end

  it "lets verification beat an outdated UA" do
    BotGuard.reset!(settings("BOT_GUARD_MIN_VERSIONS" => "chrome:151"))
    verify_cookie!
    fill(:untrusted, 1, low: true)
    get "/", headers: { "User-Agent" => chrome }

    expect(response).to have_http_status(:ok)
  end

  it "keeps a verified crawler low" do
    verify_cookie!
    fill(:untrusted, 1, low: true)
    get "/", headers: { "User-Agent" => perplexity }

    expect(response).to have_http_status(:service_unavailable)
  end

  it "caps one verified visitor under load" do
    allow(BotGuard::Metrics).to receive(:shed).and_call_original
    visitor = verify_cookie!
    2.times { expect(slots.acquire(:regular, low: false, visitor: visitor.id)).to be_present }
    fill(:regular, 1)
    get "/"

    expect(response).to have_http_status(:service_unavailable)
    expect(BotGuard::Metrics).to have_received(:shed).with("visitor_cap", tier: :regular)
  end

  it "marks who should run the check" do
    guard = BotGuard.new(->(_env) { [ 200, {}, [ "ok" ] ] })
    call = lambda do |ua, cookie = nil|
      env = Rack::MockRequest.env_for("/", "HTTP_USER_AGENT" => ua, "HTTP_COOKIE" => cookie).merge(Rails.application.env_config)
      guard.call(env).last.close
      env.values_at("hackorum.bot_guard.verified", "hackorum.bot_guard.check")
    end

    expect(call.(chrome)).to eq([ false, true ])
    expect(call.(perplexity)).to eq([ false, nil ])
    verify_cookie!
    expect(call.(chrome, "hk_v=#{Rack::Utils.escape(cookies['hk_v'])}")).to eq([ true, nil ])
  end

  it "logs visitor and verification on shed" do
    BotGuard.reset!(settings("BOT_GUARD" => "log"))
    allow(Rails.logger).to receive(:info).and_call_original
    fill(:untrusted, 2)
    get "/"

    expect(Rails.logger).to have_received(:info).with(/would_shed reason=untrusted_cap tier=untrusted .* visitor=\h{32} verified=false/)
  end

  it "serves a member when non-member slots are full" do
    log_in
    fill(:regular, 4)
    get "/"

    expect(response).to have_http_status(:ok)
  end

  it "does not count a stale session as member" do
    user = log_in
    user.update!(password: "newsecret1", password_confirmation: "newsecret1")
    fill(:untrusted, 2)
    get "/"

    expect(response).to have_http_status(:service_unavailable)
  end

  it "lets a login POST through when untrusted slots are full" do
    fill(:untrusted, 2)
    post session_path, params: { email: "x@example.com", password: "nope" }

    expect(response).not_to have_http_status(:service_unavailable)
  end

  it "turns off hover prefetch for anonymous visitors" do
    prefetch = -> { Nokogiri::HTML(response.body).at_css('meta[name="turbo-prefetch"]')&.[]("content") }
    get "/"
    expect(prefetch.call).to eq("false")

    log_in
    get "/"
    expect(response).to have_http_status(:ok)
    expect(prefetch.call).to be_nil
  end

  it "keeps the member reserve on login paths" do
    fill(:regular, 4)
    post session_path, params: { email: "x@example.com", password: "nope" }

    expect(response).to have_http_status(:service_unavailable)
  end

  it "counts a login POST against non-member slots only" do
    guard = BotGuard.new(->(_env) { [ 200, {}, [ "ok" ] ] })
    env = Rack::MockRequest.env_for("/session", method: "POST", "HTTP_USER_AGENT" => chrome).merge(Rails.application.env_config)
    _status, _headers, body = guard.call(env)

    expect(env["hackorum.bot_guard.tier"]).to eq(:untrusted)
    expect(slots.counts).to eq(nonmember: 1, untrusted: 0, low: 0, visitors: 0)
    body.close
    expect(slots.counts.values).to all(eq(0))
  end

  it "treats a tampered visitor cookie as missing" do
    cookies["hk_v"] = "garbage--deadbeef"
    get "/"

    expect(response).to have_http_status(:ok)
    expect(visitor_cookie).to be_present
    expect(cookies["hk_v"]).not_to eq("garbage--deadbeef")
    jar = ActionDispatch::Request.new(Rails.application.env_config.merge("HTTP_COOKIE" => visitor_cookie)).cookie_jar
    expect(jar.signed["hk_v"]).to match(/\A\h{32}\.\d+\z/)
  end

  it "answers outdated browsers with 406 before the controller" do
    expect_any_instance_of(ApplicationController).not_to receive(:current_user)
    expect_any_instance_of(ApplicationController).not_to receive(:dispatch)
    get "/", headers: { "User-Agent" => old_chrome }

    expect(response).to have_http_status(:not_acceptable)
    expect(response.body).to eq(Rails.public_path.join("406-unsupported-browser.html").read)
    expect(cookies["hk_v"]).to be_present
  end

  it "never sheds in log mode" do
    BotGuard.reset!(settings("BOT_GUARD" => "log"))
    fill(:untrusted, 2)
    get "/"

    expect(response).to have_http_status(:ok)
  end

  it "passes exempt paths untouched" do
    fill(:regular, 4)
    get "/up"

    expect(response).to have_http_status(:ok)
    expect(visitor_cookie).to be_nil
  end

  it "releases the slot when the app raises" do
    allow_any_instance_of(TopicsController).to receive(:index).and_raise("boom")
    begin
      get "/"
      expect(response).to have_http_status(:internal_server_error)
    rescue RuntimeError => e
      expect(e.message).to eq("boom")
    end

    expect(slots.counts.values).to all(eq(0))
  end

  it "fails open when the guard itself raises" do
    allow(BotGuard::UaInfo).to receive(:new).and_raise(NoMethodError, "kaboom")
    allow(Rails.logger).to receive(:error).and_call_original
    get "/"

    expect(response).to have_http_status(:ok)
    expect(Rails.logger).to have_received(:error).with("bot_guard error NoMethodError: kaboom").once
    expect(slots.counts.values).to all(eq(0))
  end

  it "does not run the app twice when it raises" do
    calls = 0
    guard = BotGuard.new(->(_env) { calls += 1; raise "boom" })
    env = Rack::MockRequest.env_for("/", "HTTP_USER_AGENT" => chrome).merge(Rails.application.env_config)

    expect { guard.call(env) }.to raise_error(RuntimeError, "boom")
    expect(calls).to eq(1)
    expect(slots.counts.values).to all(eq(0))
  end

  it "releases the slot when the body is closed" do
    guard = BotGuard.new(->(_env) { [ 200, {}, [ "ok" ] ] })
    env = Rack::MockRequest.env_for("/", "HTTP_USER_AGENT" => chrome).merge(Rails.application.env_config)
    _status, _headers, body = guard.call(env)

    expect(env["hackorum.bot_guard.tier"]).to eq(:untrusted)
    expect(slots.counts).to eq(nonmember: 1, untrusted: 1, low: 0, visitors: 0)
    body.close
    body.close
    expect(slots.counts.values).to all(eq(0))
  end

  it "puts low-priority crawlers in the low slot" do
    get "/", headers: { "User-Agent" => perplexity }
    expect(response).to have_http_status(:ok)

    fill(:untrusted, 1, low: true)
    get "/", headers: { "User-Agent" => perplexity }
    expect(response).to have_http_status(:service_unavailable)
  end

  it "demotes a flagged UA once clustering is on" do
    BotGuard.reset!(settings("BOT_GUARD_CLUSTER" => "on", "BOT_GUARD_CLUSTER_IPS" => "2"))
    (1..3).each do |i|
      get "/", headers: { "User-Agent" => chrome }, env: { "REMOTE_ADDR" => "198.51.100.#{i}" }
      expect(response).to have_http_status(:ok)
    end

    fill(:untrusted, 1, low: true)
    get "/", headers: { "User-Agent" => chrome }, env: { "REMOTE_ADDR" => "198.51.100.4" }
    expect(response).to have_http_status(:service_unavailable)
  end

  it "only logs a cluster flag in log mode" do
    BotGuard.reset!(settings("BOT_GUARD_CLUSTER" => "log", "BOT_GUARD_CLUSTER_IPS" => "2"))
    allow(Rails.logger).to receive(:info).and_call_original
    (1..3).each do |i|
      get "/", headers: { "User-Agent" => chrome }, env: { "REMOTE_ADDR" => "198.51.100.#{i}" }
    end
    expect(Rails.logger).to have_received(:info).with(/\Abot_guard would_flag ua=/)

    fill(:untrusted, 1, low: true)
    get "/", headers: { "User-Agent" => chrome }
    expect(response).to have_http_status(:ok)
  end

  describe "oversized User-Agent" do
    let(:huge_ua) { "a/1 " * 20_480 }
    let(:oversized_old_chrome) { "#{old_chrome} #{'x' * 500}" }
    let(:oversized_crawler) { "#{perplexity} #{'x' * 500}" }

    it "sheds an 80 KB UA quickly without parsing, clustering, or logging the raw value" do
      expect(UserAgent).not_to receive(:parse)
      expect(ActionController::AllowBrowser::BrowserBlocker).not_to receive(:new)
      allow(Rails.logger).to receive(:info).and_call_original
      fill(:untrusted, 1, low: true)

      get "/", headers: { "User-Agent" => huge_ua }

      expect(response).to have_http_status(:service_unavailable)
      expect(response.body).to include('data-hk-mode="wait"')
      expect(response.body).not_to include('data-hk-mode="check"')
      expect(BotGuard.state.clusters.size).to eq(0)
      expect(Rails.logger).to have_received(:info)
        .with(/bot_guard shed reason=low_cap tier=untrusted path=\/ ua="\[oversized:81920B\]" .* verified=false/)
    end

    it "treats an oversized UA as unverified and low-priority even with a verified cookie" do
      verify_cookie!
      expect(UserAgent).not_to receive(:parse)
      allow(Rails.logger).to receive(:info).and_call_original
      fill(:untrusted, 1, low: true)

      expect { get "/", headers: { "User-Agent" => huge_ua } }
        .not_to change { BotGuard.state.clusters.size }

      expect(response).to have_http_status(:service_unavailable)
      expect(response.body).to include('data-hk-mode="wait"')
      expect(Rails.logger).to have_received(:info)
        .with(/bot_guard shed reason=low_cap tier=untrusted path=\/ ua="\[oversized:81920B\]" .* verified=false/)
    end

    it "admits an oversized UA when slots are free without parsing, 406, check.js, or clustering" do
      expect(UserAgent).not_to receive(:parse)
      expect(ActionController::AllowBrowser::BrowserBlocker).not_to receive(:new)

      get "/", headers: { "User-Agent" => oversized_old_chrome }

      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("data-hk-mode")
      expect(BotGuard.state.clusters.size).to eq(0)
    end

    it "records env flags cleanly and never classifies an oversized UA as a crawler" do
      verify_cookie!
      expect(UserAgent).not_to receive(:parse)
      guard = BotGuard.new(->(_env) { [ 200, {}, [ "ok" ] ] })
      env = Rack::MockRequest.env_for(
        "/",
        "HTTP_USER_AGENT" => oversized_crawler,
        "HTTP_COOKIE" => "hk_v=#{Rack::Utils.escape(cookies['hk_v'])}"
      ).merge(Rails.application.env_config)

      expect { guard.call(env).last.close }
        .not_to change { BotGuard.state.clusters.size }

      expect(env["hackorum.bot_guard.tier"]).to eq(:untrusted)
      expect(env["hackorum.bot_guard.low"]).to be(true)
      expect(env["hackorum.bot_guard.verified"]).to be(false)
      expect(env["hackorum.bot_guard.check"]).to be_nil
      expect(env["hackorum.bot_guard.crawler"]).to be_nil
    end

    it "keeps signed-in members at member tier without parsing or clustering" do
      log_in
      expect(UserAgent).not_to receive(:parse)
      expect(ActionController::AllowBrowser::BrowserBlocker).not_to receive(:new)
      fill(:regular, 4)

      expect { get "/", headers: { "User-Agent" => oversized_old_chrome } }
        .not_to change { BotGuard.state.clusters.size }

      expect(response).to have_http_status(:ok)
    end

    it "preserves the login path slot exemption when untrusted and low slots are full" do
      expect(UserAgent).not_to receive(:parse)
      fill(:untrusted, 1, low: true)
      fill(:untrusted, 1)

      post session_path, params: { email: "x@example.com", password: "nope" },
                         headers: { "User-Agent" => huge_ua }

      expect(response).not_to have_http_status(:service_unavailable)
      expect(response).not_to have_http_status(:not_acceptable)

      BotGuard.reset!(settings)
      guard = BotGuard.new(->(_env) { [ 200, {}, [ "ok" ] ] })
      env = Rack::MockRequest.env_for(
        "/session", method: "POST", "HTTP_USER_AGENT" => huge_ua
      ).merge(Rails.application.env_config)
      _status, _headers, body = guard.call(env)

      expect(env["hackorum.bot_guard.tier"]).to eq(:untrusted)
      expect(env["hackorum.bot_guard.low"]).to be(true)
      expect(slots.counts).to eq(nonmember: 1, untrusted: 0, low: 0, visitors: 0)
      body.close
    end

    it "never parses or logs raw oversized UAs in log mode" do
      BotGuard.reset!(settings("BOT_GUARD" => "log"))
      expect(UserAgent).not_to receive(:parse)
      allow(Rails.logger).to receive(:info).and_call_original
      fill(:untrusted, 1, low: true)

      get "/", headers: { "User-Agent" => oversized_old_chrome }

      expect(response).to have_http_status(:ok)
      expect(BotGuard.state.clusters.size).to eq(0)
      expect(Rails.logger).to have_received(:info)
        .with(/bot_guard would_shed reason=low_cap tier=untrusted path=\/ ua="\[oversized:#{oversized_old_chrome.bytesize}B\]"/)
    end

    it "never parses oversized UAs on /ci, /api/docs, or when BOT_GUARD=off" do
      expect(UserAgent).not_to receive(:parse)
      expect(ActionController::AllowBrowser::BrowserBlocker).not_to receive(:new)

      get "/ci", headers: { "User-Agent" => oversized_old_chrome }
      expect(response).to have_http_status(:ok)

      get "/api/docs", headers: { "User-Agent" => oversized_old_chrome }
      expect(response).to have_http_status(:ok)

      BotGuard.reset!(settings("BOT_GUARD" => "off"))
      get "/", headers: { "User-Agent" => oversized_old_chrome }
      expect(response).to have_http_status(:ok)
    end

    it "still blocks normal unsupported browsers on /api/docs and when BOT_GUARD=off" do
      get "/api/docs", headers: { "User-Agent" => old_chrome }
      expect(response).to have_http_status(:not_acceptable)

      BotGuard.reset!(settings("BOT_GUARD" => "off"))
      get "/", headers: { "User-Agent" => old_chrome }
      expect(response).to have_http_status(:not_acceptable)
    end
  end
end
