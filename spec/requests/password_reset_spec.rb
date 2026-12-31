require "rails_helper"

RSpec.describe "Password reset", type: :request do
  include ActiveJob::TestHelper

  before { clear_enqueued_jobs && ActionMailer::Base.deliveries.clear }

  def issue_reset(user, email:, verified: true)
    create(:alias, user: user, person: user.person, email: email, verified_at: verified ? Time.current : nil)
    UserToken.issue!(purpose: "reset_password", user: user, email: email, ttl: 30.minutes)
  end

  it "resets password via emailed token using session handoff and security headers" do
    user = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
    al = create(:alias, user: user, email: "reset@example.com")
    user.person.update!(default_alias_id: al.id) if user.person.default_alias_id.nil?
    Alias.by_email("reset@example.com").update_all(verified_at: Time.current)

    perform_enqueued_jobs do
      post password_path, params: { email: "reset@example.com" }
      expect(response).to redirect_to(new_session_path)
    end

    raw = extract_raw_token_from_mailer
    get edit_password_path(token: raw)
    expect(response).to redirect_to(edit_password_path)
    expect(response.headers["Location"]).not_to include(raw)
    expect(response.headers["Cache-Control"]).to eq("no-store")
    expect(response.headers["Referrer-Policy"]).to eq("no-referrer")
    expect(UserToken.find_usable(raw, purpose: "reset_password")).to be_present
    expect(session[:user_id]).to be_nil

    get edit_password_path
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to eq("no-store")
    expect(response.headers["Referrer-Policy"]).to eq("same-origin")
    expect(Nokogiri::HTML(response.body).at_css('input[name="token"]')["value"]).to eq(raw)

    patch password_path, params: { token: raw, password: "newsecret", password_confirmation: "newsecret" }
    expect(response).to redirect_to(new_session_path)
    expect(flash[:notice]).to eq(PasswordsController::UPDATED)
    expect(response.headers["Cache-Control"]).to eq("no-store")
    expect(response.headers["Referrer-Policy"]).to eq("same-origin")
    expect(session[ApplicationController::PENDING_PASSWORD_RESET_TOKEN_KEY]).to be_nil

    get edit_password_path
    expect(response).to redirect_to(new_password_path)

    post session_path, params: { email: "reset@example.com", password: "newsecret" }
    expect(response).to redirect_to(root_path)
  end

  it "supports PUT /password with no-store and same-origin headers" do
    user = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
    _, raw = issue_reset(user, email: "put@example.com")

    put password_path, params: { token: raw, password: "newsecret", password_confirmation: "newsecret" }
    expect(response).to redirect_to(new_session_path)
    expect(response.headers["Cache-Control"]).to eq("no-store")
    expect(response.headers["Referrer-Policy"]).to eq("same-origin")
    expect(user.reload.authenticate("newsecret")).to be_truthy
  end

  it "does not send reset mail for unverified or deleted users" do
    unverified = create(:user, verified_at: nil)
    create(:alias, user: unverified, person: unverified.person, email: "unverified@example.com", verified_at: Time.current)
    deleted = create(:user, deleted_at: Time.current)
    create(:alias, user: deleted, person: deleted.person, email: "deleted@example.com", verified_at: Time.current)

    perform_enqueued_jobs do
      post password_path, params: { email: "unverified@example.com" }
      expect(response).to redirect_to(new_session_path)
      post password_path, params: { email: "deleted@example.com" }
      expect(response).to redirect_to(new_session_path)
    end

    expect(ActionMailer::Base.deliveries).to be_empty
  end

  it "keeps the token usable after a failed update and sets no-store/same-origin on 422" do
    user = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
    _, raw = issue_reset(user, email: "x@example.com")

    patch password_path, params: { token: raw, password: "newsecret", password_confirmation: "typo" }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.headers["Cache-Control"]).to eq("no-store")
    expect(response.headers["Referrer-Policy"]).to eq("same-origin")
    expect(Nokogiri::HTML(response.body).at_css('input[name="token"]')["value"]).to eq(raw)
    expect(user.reload.authenticate("oldsecret")).to be_truthy
    expect(UserToken.find_usable(raw)).to be_present

    patch password_path, params: { token: raw, password: "newsecret", password_confirmation: "newsecret" }
    expect(response).to redirect_to(new_session_path)
    expect(user.reload.authenticate("newsecret")).to be_truthy

    patch password_path, params: { token: raw, password: "other", password_confirmation: "other" }
    expect(response).to redirect_to(new_password_path)
    expect(user.reload.authenticate("newsecret")).to be_truthy
  end

  it "refuses a new password equal to the mail password" do
    user = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
    Mailbox.grant!(user: user, login: "resetter").change_password("mail secret one")
    _, raw = issue_reset(user, email: "x@example.com")

    patch password_path, params: { token: raw, password: "mail secret one", password_confirmation: "mail secret one" }
    expect(response).to have_http_status(:unprocessable_content)
    expect(user.reload.authenticate("oldsecret")).to be_truthy
  end

  it "invalidates other reset tokens once one is used" do
    user = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
    create(:alias, user: user, person: user.person, email: "x@example.com", verified_at: Time.current)
    _, first = UserToken.issue!(purpose: "reset_password", user: user, email: "x@example.com", ttl: 30.minutes)
    _, second = UserToken.issue!(purpose: "reset_password", user: user, email: "x@example.com", ttl: 30.minutes)

    patch password_path, params: { token: first, password: "newsecret", password_confirmation: "newsecret" }
    expect(response).to redirect_to(new_session_path)
    expect(UserToken.find_usable(second, purpose: "reset_password")).to be_nil
  end

  describe "the links of an address" do
    let(:user) { create(:user, password: "oldsecret", password_confirmation: "oldsecret") }
    let!(:address) { create(:alias, user: user, person: user.person, email: "me@example.com", verified_at: Time.current) }
    let(:tokens) { UserToken.where(purpose: "reset_password").order(:id) }

    def ask(email = "me@example.com")
      post password_path, params: { email: email }
      [ response.status, response.location, flash[:notice], flash[:alert] ]
    end

    it "sends at most 5 that still work, with the same answer", :aggregate_failures do
      unknown = ask("nobody@example.com")
      answers = Array.new(7) { ask(" Me@example.com") }
      expect(answers.uniq).to eq([ unknown ])
      expect(ActionMailer::Base.deliveries.size).to eq(5)

      other = create(:alias, user: user, person: user.person, email: "work@example.com", verified_at: Time.current)
      ask(other.email)
      expect(ActionMailer::Base.deliveries.size).to eq(6)

      travel(31.minutes) { ask }
      expect(ActionMailer::Base.deliveries.size).to eq(7)
    end

    it "counts again after a reset" do
      5.times { ask }
      patch password_path, params: { token: extract_raw_token_from_mailer, password: "newsecret", password_confirmation: "newsecret" }
      expect(response).to redirect_to(new_session_path)
      expect { ask }.to change { ActionMailer::Base.deliveries.size }.by(1)
    end

    it "deletes the link when the mail fails, with the same answer" do
      fine = ask
      allow_any_instance_of(Mail::Message).to receive(:deliver).and_raise(Net::SMTPServerBusy, "me@example.com")
      allow(Rails.logger).to receive(:error)
      expect(ask).to eq(fine)
      expect(tokens.count).to eq(1)
      expect(Rails.logger).to have_received(:error).with("Password reset mail failed: Net::SMTPServerBusy")
    end

    it "holds no lock while it sends the mail" do
      depth = User.connection.open_transactions
      expect_any_instance_of(Mail::Message).to receive(:deliver) { expect(User.connection.open_transactions).to eq(depth) }
      ask
    end

    it "needs a verified address of an active account, also later", :aggregate_failures do
      ask
      raw = extract_raw_token_from_mailer
      address.update_columns(verified_at: nil)
      get edit_password_path(token: raw)
      expect(response).to redirect_to(new_password_path)
      patch password_path, params: { token: raw, password: "newsecret", password_confirmation: "newsecret" }
      expect(response).to redirect_to(new_password_path)
      expect(user.reload.authenticate("oldsecret")).to be_truthy
      expect { ask }.not_to change(tokens, :count)

      address.update_columns(verified_at: Time.current)
      user.update_columns(deleted_at: Time.current)
      expect { ask }.not_to change(tokens, :count)
    end

    it "accepts 20 requests in an hour from an IP address, for all addresses" do
      counts = Hash.new(0)
      allow(PasswordsController.cache_store).to receive(:increment) do |key, by, **|
        counts[key] += by if key.start_with?("rate-limit")
      end
      20.times { |i| expect(ask("nobody#{i}@example.com")[1]).to end_with("/session/new") }
      expect(ask[3]).to eq("Too many requests. Try again later.")
      expect(ask("nobody@example.com")).to eq(ask)
      expect(ActionMailer::Base.deliveries).to be_empty
    end
  end

  it "clears any stale session token when an explicit query token is invalid, empty, non-string, expired, consumed, or inactive" do
    active = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
    _, valid_raw = issue_reset(active, email: "a@example.com")

    unverified = create(:user, verified_at: nil)
    _, unverified_raw = issue_reset(unverified, email: "u@example.com")

    deleted = create(:user, deleted_at: Time.current)
    _, deleted_raw = issue_reset(deleted, email: "d@example.com")

    unverified_addr_user = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
    _, unverified_addr_raw = issue_reset(unverified_addr_user, email: "unveraddr@example.com", verified: false)

    expired_token, expired_raw = UserToken.issue!(purpose: "reset_password", user: active, email: "a@example.com", ttl: 30.minutes)
    expired_token.update!(expires_at: 1.minute.ago)

    consumed_token, consumed_raw = UserToken.issue!(purpose: "reset_password", user: active, email: "a@example.com", ttl: 30.minutes)
    consumed_token.consume!

    [
      "token=bogus",
      "token=",
      "token[]=x",
      "token=#{expired_raw}",
      "token=#{consumed_raw}",
      "token=#{unverified_raw}",
      "token=#{deleted_raw}",
      "token=#{unverified_addr_raw}"
    ].each do |qs|
      get edit_password_path(token: valid_raw)
      expect(response).to redirect_to(edit_password_path)

      get "#{edit_password_path}?#{qs}"
      expect(response).to redirect_to(new_password_path), "expected redirect for #{qs}"
      expect(flash[:alert]).to eq("Invalid or expired token")
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(response.headers["Referrer-Policy"]).to eq("no-referrer")
      expect(session[ApplicationController::PENDING_PASSWORD_RESET_TOKEN_KEY]).to be_nil

      get edit_password_path
      expect(response).to redirect_to(new_password_path)
    end
  end

  it "redirects GET /password/edit with an unrelated query string cleanly and clears stale tokens when unusable" do
    user = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
    token, raw = issue_reset(user, email: "lang@example.com")

    get edit_password_path(token: raw)
    expect(response).to redirect_to(edit_password_path)

    get edit_password_path(lang: "en")
    expect(response).to redirect_to(edit_password_path)
    expect(response.headers["Cache-Control"]).to eq("no-store")
    expect(response.headers["Referrer-Policy"]).to eq("no-referrer")
    expect(session[ApplicationController::PENDING_PASSWORD_RESET_TOKEN_KEY]).to eq(raw)

    token.consume!
    get edit_password_path(lang: "en")
    expect(response).to redirect_to(new_password_path)
    expect(flash[:alert]).to eq("Invalid or expired token")
    expect(session[ApplicationController::PENDING_PASSWORD_RESET_TOKEN_KEY]).to be_nil
  end

  it "hands off reset_password tokens from GET /verify directly to clean /password/edit and rejects inactive or unverified addresses" do
    active = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
    _, active_raw = issue_reset(active, email: "v@example.com")

    get verification_path(token: active_raw)
    expect(response).to redirect_to(edit_password_path)
    expect(response.headers["Location"]).not_to include(active_raw)
    expect(response.headers["Cache-Control"]).to eq("no-store")
    expect(response.headers["Referrer-Policy"]).to eq("no-referrer")
    expect(session[ApplicationController::PENDING_PASSWORD_RESET_TOKEN_KEY]).to eq(active_raw)
    expect(session[ApplicationController::PENDING_VERIFICATION_TOKEN_KEY]).to be_nil

    get edit_password_path
    expect(response).to have_http_status(:ok)
    expect(Nokogiri::HTML(response.body).at_css('input[name="token"]')["value"]).to eq(active_raw)

    unverified = create(:user, verified_at: nil)
    _, unverified_raw = issue_reset(unverified, email: "uv@example.com")

    get verification_path(token: unverified_raw)
    expect(response).to redirect_to(root_path)
    expect(flash[:alert]).to eq(VerificationsController::INVALID_LINK_ALERT)

    removed_addr_user = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
    _, removed_addr_raw = issue_reset(removed_addr_user, email: "removed@example.com", verified: false)

    get verification_path(token: removed_addr_raw)
    expect(response).to redirect_to(root_path)
    expect(flash[:alert]).to eq(VerificationsController::INVALID_LINK_ALERT)
  end

  it "treats the submitted form body token as authoritative on PATCH and PUT and ignores query tokens" do
    [ :patch, :put ].each do |method|
      user_form = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
      user_query = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
      user_session = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
      _, raw_form = issue_reset(user_form, email: "form-#{method}@example.com")
      _, raw_query = issue_reset(user_query, email: "query-#{method}@example.com")
      _, raw_session = issue_reset(user_session, email: "session-#{method}@example.com")

      get edit_password_path(token: raw_session)
      expect(response).to redirect_to(edit_password_path)

      public_send(
        method,
        password_path(token: raw_query),
        params: { token: raw_form, password: "newsecret", password_confirmation: "newsecret" }
      )
      expect(response).to redirect_to(new_session_path)
      expect(user_form.reload.authenticate("newsecret")).to be_truthy
      expect(user_query.reload.authenticate("oldsecret")).to be_truthy
      expect(user_session.reload.authenticate("oldsecret")).to be_truthy
      expect(session[ApplicationController::PENDING_PASSWORD_RESET_TOKEN_KEY]).to be_nil

      # Absent form field must be rejected even when query string and session carry valid tokens
      get edit_password_path(token: raw_session)
      expect(response).to redirect_to(edit_password_path)

      public_send(
        method,
        password_path(token: raw_query),
        params: { password: "newsecret", password_confirmation: "newsecret" }
      )
      expect(response).to redirect_to(new_password_path)
      expect(flash[:alert]).to eq("Invalid or expired token")
      expect(user_query.reload.authenticate("oldsecret")).to be_truthy
      expect(user_session.reload.authenticate("oldsecret")).to be_truthy
      expect(session[ApplicationController::PENDING_PASSWORD_RESET_TOKEN_KEY]).to be_nil
    end
  end

  it "rejects non-string or inactive tokens on PATCH" do
    user_b = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
    _, raw_b = issue_reset(user_b, email: "b@example.com")

    get edit_password_path(token: raw_b)
    patch password_path, params: { token: [ raw_b ], password: "newsecret", password_confirmation: "newsecret" }
    expect(response).to redirect_to(new_password_path)
    expect(flash[:alert]).to eq("Invalid or expired token")
    expect(session[ApplicationController::PENDING_PASSWORD_RESET_TOKEN_KEY]).to be_nil

    deleted = create(:user, deleted_at: Time.current)
    _, deleted_raw = issue_reset(deleted, email: "del@example.com")
    patch password_path, params: { token: deleted_raw, password: "newsecret", password_confirmation: "newsecret" }
    expect(response).to redirect_to(new_password_path)
  end

  describe "with forgery protection enabled" do
    around do |example|
      prev = ActionController::Base.allow_forgery_protection
      ActionController::Base.allow_forgery_protection = true
      example.run
    ensure
      ActionController::Base.allow_forgery_protection = prev
    end

    it "redirects ?lang=en before rendering, accepts same-origin form submission, and rejects Origin: null" do
      user = create(:user, password: "oldsecret", password_confirmation: "oldsecret")
      token, raw = issue_reset(user, email: "csrf@example.com")

      get edit_password_path(token: raw)
      expect(response).to redirect_to(edit_password_path)
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(response.headers["Referrer-Policy"]).to eq("no-referrer")

      get edit_password_path(lang: "en")
      expect(response).to redirect_to(edit_password_path)
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(response.headers["Referrer-Policy"]).to eq("no-referrer")

      get edit_password_path
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(response.headers["Referrer-Policy"]).to eq("same-origin")

      doc = Nokogiri::HTML(response.body)
      csrf = doc.at_css('input[name="authenticity_token"]')["value"]
      hidden_token = doc.at_css('input[name="token"]')["value"]
      expect(csrf).to be_present
      expect(hidden_token).to eq(raw)

      post password_path,
           params: { _method: "patch", authenticity_token: csrf, token: hidden_token,
                     password: "newsecret", password_confirmation: "newsecret" },
           headers: { "Origin" => "null" }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(response.headers["Referrer-Policy"]).to eq("same-origin")
      expect(token.reload).not_to be_consumed
      expect(user.reload.authenticate("oldsecret")).to be_truthy

      post password_path,
           params: { _method: "patch", authenticity_token: csrf, token: hidden_token,
                     password: "newsecret", password_confirmation: "newsecret" },
           headers: { "Origin" => "http://www.example.com" }
      expect(response).to redirect_to(new_session_path)
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(response.headers["Referrer-Policy"]).to eq("same-origin")
      expect(token.reload).to be_consumed
      expect(user.reload.authenticate("newsecret")).to be_truthy
    end

    it "sets no-store and no-referrer on allow_browser 406 responses for /password/edit" do
      get edit_password_path(token: "secret123"), headers: {
        "User-Agent" => "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/90.0.4430.93 Safari/537.36"
      }
      expect(response).to have_http_status(:not_acceptable)
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(response.headers["Referrer-Policy"]).to eq("no-referrer")
    end
  end

  def extract_raw_token_from_mailer
    mail = ActionMailer::Base.deliveries.last
    expect(mail).to be_present
    url = mail.body.encoded[%r{https?://[^\s]+}]
    Rack::Utils.parse_query(URI.parse(url).query)["token"]
  end
end
