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

  it "throttles a crawler family across IPs" do
    headers = { "User-Agent" => perplexity }
    [ "198.51.100.1", "198.51.100.2" ].each do |ip|
      get "/", headers: headers, env: { "REMOTE_ADDR" => ip }
      expect(response).to have_http_status(:ok)
    end
    get "/", headers: headers, env: { "REMOTE_ADDR" => "198.51.100.3" }

    expect(response).to have_http_status(:too_many_requests)
  end

  it "never throttles members" do
    user = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
    create(:alias, user: user, person: user.person, email: "me@example.com", verified_at: Time.current)
    post session_path, params: { email: "me@example.com", password: "oldsecret" }
    expect(response).to redirect_to(root_path)

    10.times do
      get "/"
      expect(response).to have_http_status(:ok)
    end
  end

  it "only tracks in log mode" do
    use_settings("BOT_GUARD" => "log")
    allow(Rails.logger).to receive(:info).and_call_original

    5.times do
      get "/", headers: { "User-Agent" => perplexity }
      expect(response).to have_http_status(:ok)
    end
    expect(Rails.logger).to have_received(:info)
      .with(%r{\Abot_guard would_throttle rule=site/crawler discriminator=perplexitybot path=/\z}).exactly(3).times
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
    expect(response.headers["Referrer-Policy"]).to eq("no-referrer")
  end

  it "only tracks login POSTs in log mode" do
    use_settings("BOT_GUARD" => "log")
    11.times do
      post session_path, params: { email: "x@example.com", password: "nope" }, env: { "REMOTE_ADDR" => "198.51.100.1" }
      expect(response).not_to have_http_status(:too_many_requests)
    end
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

  it "bounds site/crawler keys to at most 512 bytes for normal UAs" do
    max_bot = "#{'a' * 509}bot"
    expect(max_bot.bytesize).to eq(512)

    3.times { get "/", headers: { "User-Agent" => max_bot } }
    expect(response).to have_http_status(:too_many_requests)

    store_keys = Rack::Attack.cache.store.instance_variable_get(:@data).keys
    expect(store_keys).to all(include(max_bot))
    expect(store_keys.first.bytesize).to be <= 600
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
