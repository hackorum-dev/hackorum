# frozen_string_literal: true

require "rails_helper"
require "jwt"

RSpec.describe "OmniAuth Google OAuth2 full flow", :webmock, type: :request do
  let(:client_id) { "test-client-id.apps.googleusercontent.com" }
  let(:client_secret) { "test-client-secret" }

  before do
    @old_test_mode = OmniAuth.config.test_mode
    @old_validation = OmniAuth.config.request_validation_phase
    OmniAuth.config.test_mode = false
    OmniAuth.config.request_validation_phase = nil
    @old_auth = Rails.application.env_config.delete("omniauth.auth")
    @old_params = Rails.application.env_config.delete("omniauth.params")
  end

  after do
    OmniAuth.config.test_mode = @old_test_mode
    OmniAuth.config.request_validation_phase = @old_validation
    Rails.application.env_config["omniauth.auth"] = @old_auth if @old_auth
    Rails.application.env_config["omniauth.params"] = @old_params if @old_params
  end

  def stub_google_exchange(uid:, email:, name: "Flow User")
    allow_any_instance_of(OmniAuth::Strategies::GoogleOauth2).to receive(:setup_phase) do |strategy|
      strategy.options[:client_id] = client_id
      strategy.options[:client_secret] = client_secret
      OMNIAUTH_SETUP_PROC.call(strategy.env)
    end

    now = Time.now.to_i
    id_token = JWT.encode(
      {
        "iss" => "https://accounts.google.com",
        "aud" => client_id,
        "sub" => uid,
        "email" => email,
        "email_verified" => true,
        "iat" => now,
        "nbf" => now - 5,
        "exp" => now + 3600
      },
      nil,
      "none"
    )

    stub_request(:post, "https://oauth2.googleapis.com/token")
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: {
          access_token: "fake-access-token",
          token_type: "Bearer",
          expires_in: 3600,
          id_token: id_token
        }.to_json
      )

    stub_request(:get, "https://www.googleapis.com/oauth2/v3/userinfo")
      .with(headers: { "Authorization" => "Bearer fake-access-token" })
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: {
          sub: uid,
          email: email,
          email_verified: true,
          name: name
        }.to_json
      )

    stub_request(:post, "https://www.googleapis.com/oauth2/v3/tokeninfo")
      .with(body: { "access_token" => "fake-access-token" })
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: { aud: client_id, azp: client_id, sub: uid }.to_json
      )
  end

  it "exchanges code, verifies JWT claims, fetches userinfo, and signs in" do
    stub_google_exchange(uid: "google-flow-uid-1", email: "flow@example.com")

    post "/auth/google_oauth2"
    expect(response).to have_http_status(:redirect)
    auth_uri = URI.parse(response.location)
    expect(auth_uri.host).to eq("accounts.google.com")
    state = Rack::Utils.parse_query(auth_uri.query)["state"]
    expect(state).to be_present

    expect {
      get "/auth/google_oauth2/callback", params: { code: "fake-code", state: state }
    }.to change(User, :count).by(1).and change(Identity, :count).by(1)

    expect(response).to redirect_to(root_path)
    identity = Identity.find_by!(uid: "google-flow-uid-1")
    expect(identity.email).to eq("flow@example.com")
    expect(identity.user.aliases.by_email("flow@example.com")).to exist
    expect(User.from_session(session)).to eq(identity.user)
  end

  it "preserves link=1 across the real middleware round trip and clears omniauth session data" do
    user = create(:user)
    sign_in_as(user)
    stub_google_exchange(uid: "google-flow-link-1", email: "linked@example.com")

    post "/auth/google_oauth2?link=1"
    expect(response).to have_http_status(:redirect)
    state = Rack::Utils.parse_query(URI.parse(response.location).query)["state"]

    expect {
      get "/auth/google_oauth2/callback", params: { code: "fake-code", state: state }
    }.to change(Identity, :count).by(1).and change(User, :count).by(0)

    expect(response).to redirect_to(settings_account_path)
    expect(Identity.find_by!(uid: "google-flow-link-1").user).to eq(user)
    expect(session.keys.grep(/\Aomniauth\./)).to be_empty
  end

  describe "cancelled at google" do
    def cancel(path)
      stub_google_exchange(uid: "cancelled", email: "cancelled@example.com")
      post path
      state = Rack::Utils.parse_query(URI.parse(response.location).query)["state"]
      get "/auth/google_oauth2/callback", params: { error: "access_denied", state: state }
      follow_redirect!
    end

    it "goes back to the account settings when signed in" do
      sign_in_as(create(:user))
      cancel("/auth/google_oauth2?send=1")
      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to eq("Cancelled at Google. Nothing was changed.")
      expect(Identity.count).to eq(0)
    end

    it "goes back to the sign in page and keeps a verification that waits" do
      user = create(:user)
      _, raw = UserToken.issue!(purpose: "add_alias", user: user, email: "new@example.com", ttl: 1.hour)
      get verification_path(token: raw)
      follow_redirect!
      expect(session[:return_to_verify]).to be_present

      cancel("/auth/google_oauth2")

      expect(response).to redirect_to(new_session_path)
      expect(session[:pending_verification_token]).to eq(raw)
      expect(session[:return_to_verify]).to be_present
      follow_redirect!
      expect(response.body).to include("Cancelled at Google")
    end

    it "has a message for other errors, without text from the address" do
      get "/auth/failure", params: { message: "<b>call this number</b>" }
      expect(response).to redirect_to(new_session_path)
      expect(flash[:alert]).to eq("Google reported an error. Nothing was changed, please try again.")

      get "/auth/failure", params: { message: { a: 1 } }
      expect(response).to redirect_to(new_session_path)
    end
  end

  it "asks for the permission to send only with the send parameter" do
    stub_google_exchange(uid: "x", email: "x@example.com")
    scope = ->(path) { post path; Rack::Utils.parse_query(URI.parse(response.location).query)["scope"].to_s }
    expect(scope.call("/auth/google_oauth2?send=1")).to include("gmail.send")
    expect(scope.call("/auth/google_oauth2?resend=1")).not_to include("gmail.send")
  end
end
