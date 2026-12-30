require "rails_helper"

RSpec.describe "Bot guard check endpoints", type: :request do
  let(:chrome) { "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Safari/537.36" }
  let(:firefox) { "Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0" }

  def use_settings(extra = {})
    BotGuard.reset!(BotGuard::Settings.from_env({ "BOT_GUARD_POW_BITS" => "4" }.merge(extra), max_threads: 5))
  end

  def slots = BotGuard.state.slots

  def fill(tier, count)
    count.times { expect(slots.acquire(tier, low: false)).to be_present }
  end

  def solve(challenge, bits)
    (0..).find { |n| BotGuard::Proof.leading_zero_bits(Digest::SHA256.digest("#{challenge}.#{n}")) >= bits }.to_s
  end

  def fetch_challenge(session = self, **opts)
    session.get "/hk/challenge", **opts
    expect(session.response).to have_http_status(:ok)
    session.response.parsed_body["challenge"]
  end

  def verify_from(ip, ua)
    s = open_session
    headers = { "User-Agent" => ua }
    env = { "REMOTE_ADDR" => ip }
    challenge = fetch_challenge(s, headers:, env:)
    s.post "/hk/verify", params: { challenge:, nonce: solve(challenge, 4) }, headers:, env: env
    s.response.status
  end

  before { use_settings }

  it "issues a cookie with the challenge" do
    get "/hk/challenge"

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("application/json")
    expect(response.headers["cache-control"]).to eq("no-store")
    expect(response.parsed_body["bits"]).to eq(4)
    visitor = read_visitor_cookie
    expect(visitor).to be_present
    challenge = response.parsed_body["challenge"]
    expect(BotGuard::Proof.valid?(visitor_id: visitor.id, challenge:, nonce: solve(challenge, 4), bits: 4, now: Time.current)).to be(true)
  end

  it "verifies a solved challenge" do
    challenge = fetch_challenge
    post "/hk/verify", params: { challenge:, nonce: solve(challenge, 4) }
    expect(response).to have_http_status(:no_content)

    fill(:untrusted, 2)
    get "/"
    expect(response).to have_http_status(:ok)
  end

  it "keeps id and first_seen on verify" do
    challenge = fetch_challenge
    before = read_visitor_cookie
    post "/hk/verify", params: { challenge:, nonce: solve(challenge, 4) }
    after = read_visitor_cookie

    expect(after.id).to eq(before.id)
    expect(after.first_seen).to eq(before.first_seen)
    expect(after.verified_at).to be_present
  end

  it "rejects a wrong nonce" do
    challenge = fetch_challenge
    nonce = (0..).find { |n| BotGuard::Proof.leading_zero_bits(Digest::SHA256.digest("#{challenge}.#{n}")) < 4 }.to_s
    post "/hk/verify", params: { challenge:, nonce: }
    expect(response).to have_http_status(:forbidden)

    fill(:untrusted, 2)
    get "/"
    expect(response).to have_http_status(:service_unavailable)
  end

  it "rejects a challenge from another cookie" do
    a = open_session
    b = open_session
    challenge = fetch_challenge(a)
    fetch_challenge(b)
    b.post "/hk/verify", params: { challenge:, nonce: solve(challenge, 4) }

    expect(b.response).to have_http_status(:forbidden)
  end

  it "answers 400 without a cookie" do
    post "/hk/verify", params: { challenge: "1.#{'0' * 32}", nonce: "1" }

    expect(response).to have_http_status(:bad_request)
  end

  it "takes no slot" do
    fill(:regular, 4)
    get "/hk/challenge"

    expect(response).to have_http_status(:ok)
  end

  it "answers 405 to other methods" do
    post "/hk/challenge"
    expect(response).to have_http_status(:method_not_allowed)

    get "/hk/verify"
    expect(response).to have_http_status(:method_not_allowed)
  end

  it "stops verifying a UA that verifies from too many IPs" do
    use_settings("BOT_GUARD_VERIFY_UA_MAX" => "2", "BOT_GUARD_VERIFY_UA_IPS" => "2")

    expect(verify_from("198.51.100.1", chrome)).to eq(204)
    expect(verify_from("198.51.100.2", chrome)).to eq(204)
    expect(verify_from("198.51.100.3", chrome)).to eq(429)
    expect(verify_from("198.51.100.4", chrome)).to eq(429)
    expect(verify_from("198.51.100.5", firefox)).to eq(204)
  end

  it "leaves a flagged UA unverified" do
    use_settings("BOT_GUARD_VERIFY_UA_MAX" => "2", "BOT_GUARD_VERIFY_UA_IPS" => "2")
    3.times { |i| verify_from("198.51.100.#{i + 1}", chrome) }
    allow(BotGuard::Metrics).to receive(:verify).and_call_original

    headers = { "User-Agent" => chrome }
    env = { "REMOTE_ADDR" => "198.51.100.9" }
    challenge = fetch_challenge(headers:, env:)
    post "/hk/verify", params: { challenge:, nonce: solve(challenge, 4) }, headers:, env: env
    expect(response).to have_http_status(:too_many_requests)
    expect(BotGuard::Metrics).to have_received(:verify).with("flagged")

    fill(:untrusted, 2)
    get "/", headers:, env: env
    expect(response).to have_http_status(:service_unavailable)
  end

  it "only logs in verify log mode" do
    use_settings("BOT_GUARD_VERIFY_UA_MAX" => "2", "BOT_GUARD_VERIFY_UA_IPS" => "2", "BOT_GUARD_VERIFY_UA" => "log")
    allow(Rails.logger).to receive(:info).and_call_original

    (1..4).each { |i| expect(verify_from("198.51.100.#{i}", chrome)).to eq(204) }
    expect(Rails.logger).to have_received(:info).with(/would_flag_verify/)
  end

  it "is gone when the guard is off" do
    use_settings("BOT_GUARD" => "off")
    get "/hk/challenge"
    expect(response).to have_http_status(:not_found)

    post "/hk/verify", params: { challenge: "1.#{'0' * 32}", nonce: "1" }
    expect(response).to have_http_status(:not_found)
  end

  it "counts verifications" do
    allow(BotGuard::Metrics).to receive(:verify).and_call_original
    challenge = fetch_challenge
    post "/hk/verify", params: { challenge:, nonce: "x" }
    post "/hk/verify", params: { challenge:, nonce: solve(challenge, 4) }

    expect(BotGuard::Metrics).to have_received(:verify).with("bad")
    expect(BotGuard::Metrics).to have_received(:verify).with("ok")
  end

  describe "oversized User-Agent" do
    let(:huge_ua) { "x" * 513 }

    it "refuses an admitted POST /hk/verify with 400 without clustering, logging, or verifying" do
      allow(Rails.logger).to receive(:info).and_call_original
      challenge = fetch_challenge
      post "/hk/verify", params: { challenge:, nonce: solve(challenge, 4) }, headers: { "User-Agent" => huge_ua }

      expect(response).to have_http_status(:bad_request)
      expect(BotGuard.state.verify_clusters.size).to eq(0)
      expect(read_visitor_cookie.verified_at).to be_nil
      expect(Rails.logger).not_to have_received(:info).with(/#{Regexp.escape(huge_ua)}/)
    end

    it "preserves earlier 429, 404, and 405 responses for oversized UAs" do
      freeze_time do
        old_store = Rack::Attack.cache.store
        Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new
        begin
          30.times { get "/hk/challenge", env: { "REMOTE_ADDR" => "198.51.100.77" } }
          post "/hk/verify", params: { challenge: "1.#{'0' * 32}", nonce: "1" },
                             headers: { "User-Agent" => huge_ua },
                             env: { "REMOTE_ADDR" => "198.51.100.77" }
          expect(response).to have_http_status(:too_many_requests)
        ensure
          Rack::Attack.cache.store = old_store
        end
      end

      get "/hk/verify", headers: { "User-Agent" => huge_ua }
      expect(response).to have_http_status(:method_not_allowed)

      use_settings("BOT_GUARD" => "off")
      post "/hk/verify", params: { challenge: "1.#{'0' * 32}", nonce: "1" }, headers: { "User-Agent" => huge_ua }
      expect(response).to have_http_status(:not_found)
    end
  end
end
