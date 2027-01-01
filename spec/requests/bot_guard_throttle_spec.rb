require "rails_helper"

RSpec.describe "Bot guard throttles", type: :request do
  let(:chrome) { "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Safari/537.36" }
  let(:perplexity) { "Mozilla/5.0 AppleWebKit/537.36 (KHTML, like Gecko; compatible; PerplexityBot/1.0; +https://perplexity.ai/perplexitybot)" }

  def use_settings(extra = {})
    env = { "BOT_GUARD_REGULAR_RPM" => "3", "BOT_GUARD_CRAWLER_RPM" => "2" }.merge(extra)
    BotGuard.reset!(BotGuard::Settings.from_env(env, max_threads: 50))
  end

  around do |example|
    old_store = Rack::Attack.cache.store
    Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new
    example.run
  ensure
    Rack::Attack.cache.store = old_store
  end

  before do
    freeze_time
    use_settings
  end

  it "throttles a busy regular" do
    verify_cookie!
    3.times do
      get "/"
      expect(response).to have_http_status(:ok)
    end
    get "/"

    expect(response).to have_http_status(:too_many_requests)
    expect(response.headers["retry-after"]).to be_present
  end

  def crawl(ip, agent = perplexity)
    get "/", headers: { "User-Agent" => agent }, env: { "REMOTE_ADDR" => ip }
    response.status
  end

  it "shares one allowance across crawler families and command line clients at an address" do
    expect(crawl("198.51.100.1")).to eq(200)
    expect(crawl("::ffff:198.51.100.1", "curl/8")).to eq(200)
    expect(crawl("198.51.100.1", "AnotherBot")).to eq(429)
    expect(response.headers["retry-after"].to_i).to be_between(1, 60)
    expect(crawl("198.51.100.2")).to eq(200)
  end

  it "counts crawlers per IPv6 /64" do
    expect(crawl("2001:db8:1::1")).to eq(200)
    expect(crawl("2001:db8:1::2")).to eq(200)
    expect(crawl("2001:db8:1::3")).to eq(429)
    expect(crawl("2001:db8:1:1::1")).to eq(200)
  end

  def sign_in_member
    user = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
    create(:alias, user: user, person: user.person, email: "me@example.com", verified_at: Time.current)
    post session_path, params: { email: "me@example.com", password: "oldsecret" }
    expect(response).to redirect_to(root_path)
  end

  it "never throttles members" do
    sign_in_member
    10.times do
      get "/", headers: { "User-Agent" => perplexity }
      expect(response).to have_http_status(:ok)
    end
  end

  it "exempts members from the shared login count" do
    sign_in_member
    11.times do
      post "/registration.html"
      expect(response).to be_redirect
    end
  end

  it "only tracks in log mode" do
    use_settings("BOT_GUARD" => "log")
    allow(Rails.logger).to receive(:info).and_call_original

    [ perplexity, "curl/8", "AnotherBot" ].each do |agent|
      expect(crawl("198.51.100.1", agent)).to eq(200)
    end
    expect(Rails.logger).to have_received(:info)
      .with("bot_guard would_throttle rule=site/crawler discriminator=198.51.100.1 path=/").once
  end

  it "counts only the four create actions together after method and path normalization" do
    get "/session/new"
    post "/session", params: { _method: "delete" }
    patch "/password"
    post "/session/new"
    post "/registration.a.b"

    %w[/session /session/ //session.html /registration //registration.json/ /verify /verify.html /password// /password.html /session].each do |path|
      post "http://www.example.com#{path}", params: { email: "invalid", token: "invalid" }
      expect(request.path_parameters[:action]).to eq("create"), path
      expect(response).not_to have_http_status(:too_many_requests)
    end

    %w[session registration verify password].each do |action|
      post "http://www.example.com//#{action}.html/"
      expect(response).to have_http_status(:too_many_requests)
      expect(response.headers["retry-after"].to_i).to be_between(1, 60)
    end
  end

  it "does not count site requests in off mode" do
    use_settings("BOT_GUARD" => "off")
    3.times { expect(crawl("198.51.100.1")).to eq(200) }
    11.times do
      post "/registration.html"
      expect(response).to be_redirect
    end
    expect(Rack::Attack.cache.store.instance_variable_get(:@data)).to be_empty
  end

  %w[guest member].each do |visitor|
    it "keeps APIs and docs available to a #{visitor} with all guest slots taken" do
      token = ApiToken.issue!(user: create(:user), name: "test").last
      limits = Rails.configuration.x.api_rate_limit
      member = visitor == "member"
      sign_in_member if member
      BotGuard.reset!(BotGuard::Settings.from_env({}, max_threads: 5))
      slots = BotGuard.state.slots
      BotGuard.state.settings.nonmember_cap.times { expect(slots.acquire(:regular, low: false)).to eq(:regular) }
      get "/help"
      expect(response.status).to eq(member ? 200 : 503)
      get "/api/docs"
      expect(response).to have_http_status(:ok)
      get "/api/v1/mailing_lists"
      expect(response).to have_http_status(:ok)
      expect(response.headers["RateLimit-Limit"]).to eq(limits.anonymous.to_s)
      get "/api/v1/me", headers: { "Authorization" => "Bearer #{token}" }
      expect(response).to have_http_status(:ok)
      expect(response.headers["RateLimit-Limit"]).to eq(limits.token.to_s)

      with_env("LINEAGE_API_TOKEN" => "test") do
        %w[lineage classify triage].each do |api|
          post "/api/#{api}/claims"
          expect(response).to have_http_status(:unauthorized)
        end
      end
    end
  end

  it "throttles login POSTs per IP" do
    10.times do
      post session_path, params: { email: "x@example.com", password: "nope" }, env: { "REMOTE_ADDR" => "198.51.100.1" }
      expect(response).not_to have_http_status(:too_many_requests)
    end
    post session_path, params: { email: "x@example.com", password: "nope" }, env: { "REMOTE_ADDR" => "198.51.100.1" }
    expect(response).to have_http_status(:too_many_requests)

    post session_path, params: { email: "x@example.com", password: "nope" }, env: { "REMOTE_ADDR" => "198.51.100.2" }
    expect(response).not_to have_http_status(:too_many_requests)
  end

  it "throttles POST /verify under login POSTs per IP" do
    10.times do
      post verification_path, params: { token: "bogus" }, env: { "REMOTE_ADDR" => "198.51.100.9" }
      expect(response).not_to have_http_status(:too_many_requests)
    end
    post verification_path, params: { token: "bogus" }, env: { "REMOTE_ADDR" => "198.51.100.9" }
    expect(response).to have_http_status(:too_many_requests)
    expect(response.headers["Cache-Control"]).to eq("no-store")
    expect(response.headers["Referrer-Policy"]).to eq("same-origin")
  end

  it "only tracks login POSTs in log mode" do
    use_settings("BOT_GUARD" => "log")
    allow(Rails.logger).to receive(:info).and_call_original
    11.times do
      post "/registration.html", env: { "REMOTE_ADDR" => "198.51.100.1" }
      expect(response).to be_redirect
    end
    expect(Rails.logger).to have_received(:info)
      .with("bot_guard would_throttle rule=site/login discriminator=198.51.100.1 path=/registration.html").once
  end

  it "throttles check requests per IP" do
    30.times do
      get "/hk/challenge", env: { "REMOTE_ADDR" => "198.51.100.1" }
      expect(response).to have_http_status(:ok)
    end
    get "/hk/challenge", env: { "REMOTE_ADDR" => "198.51.100.1" }
    expect(response).to have_http_status(:too_many_requests)

    get "/hk/challenge", env: { "REMOTE_ADDR" => "198.51.100.2" }
    expect(response).to have_http_status(:ok)
  end

  it "counts a crawler 429 as a shed" do
    allow(BotGuard::Metrics).to receive(:shed).and_call_original
    3.times { get "/", headers: { "User-Agent" => perplexity } }

    expect(response).to have_http_status(:too_many_requests)
    expect(BotGuard::Metrics).to have_received(:shed).with("rate_crawler", tier: :untrusted).once
  end

  it "never creates a site/crawler key for an oversized UA or throttles a real crawler with it" do
    huge_bot = "#{'a' * 80_000}bot"
    padded_perplexity = "#{perplexity} #{'x' * 500}"

    [ huge_bot, padded_perplexity ].each do |ua|
      4.times do
        get "/", headers: { "User-Agent" => ua }
        expect(response).to have_http_status(:ok)
      end
    end

    store_keys = Rack::Attack.cache.store.instance_variable_get(:@data).keys
    expect(store_keys).to be_empty

    get "/", headers: { "User-Agent" => perplexity }
    expect(response).to have_http_status(:ok)
  end

  it "never tracks a site/crawler key or logs an oversized discriminator in log mode" do
    use_settings("BOT_GUARD" => "log")
    allow(Rails.logger).to receive(:info).and_call_original
    huge_bot = "#{'a' * 80_000}bot"

    4.times do
      get "/", headers: { "User-Agent" => huge_bot }
      expect(response).to have_http_status(:ok)
    end

    expect(Rack::Attack.cache.store.instance_variable_get(:@data).keys).to be_empty
    expect(Rails.logger).not_to have_received(:info).with(/would_throttle/)
  end

  it "uses the address even for a 512 byte crawler UA" do
    max_bot = "#{'a' * 509}bot"
    expect(max_bot.bytesize).to eq(512)

    3.times { crawl("198.51.100.1", max_bot) }
    expect(response).to have_http_status(:too_many_requests)

    store_keys = Rack::Attack.cache.store.instance_variable_get(:@data).keys
    expect(store_keys).to contain_exactly(/site\/crawler:198\.51\.100\.1\z/)
  end

  it "still throttles login POSTs from an oversized UA" do
    huge_ua = "x" * 600
    10.times do
      post session_path, params: { email: "x@example.com", password: "nope" },
                         headers: { "User-Agent" => huge_ua },
                         env: { "REMOTE_ADDR" => "198.51.100.88" }
      expect(response).not_to have_http_status(:too_many_requests)
    end
    post session_path, params: { email: "x@example.com", password: "nope" },
                       headers: { "User-Agent" => huge_ua },
                       env: { "REMOTE_ADDR" => "198.51.100.88" }
    expect(response).to have_http_status(:too_many_requests)
  end
end
