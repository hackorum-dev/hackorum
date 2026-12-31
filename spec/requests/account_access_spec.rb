require "rails_helper"

RSpec.describe "Access to an account", type: :request do
  let(:user) { create(:user, username: "owner", password: "oldsecret", password_confirmation: "oldsecret") }
  let!(:address) { create(:alias, user: user, person: user.person, email: "me@example.com", verified_at: 2.days.ago) }

  def sign_in(email: "me@example.com", password: "oldsecret", browser: self)
    browser.post session_path, params: { email: email, password: password }
    expect(browser.response).to redirect_to(root_path)
  end

  def signed_in?(browser = self)
    browser.get settings_account_path
    browser.response.status == 200
  end

  # another request changes the account after this one read it
  def before_the_lock
    done = false
    allow(User).to receive(:lock_accounts).and_wrap_original do |original, *users|
      yield unless done
      done = true
      original.call(*users)
    end
  end

  describe "sessions" do
    let(:other) { open_session }

    it "keeps the sessions from before the generations" do
      old = OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, "session:#{user.id}:#{user.password_digest}")[0, 32]
      expect(user.session_fingerprint).to eq(old)
    end

    it "ends all others and copies of the own cookie" do
      sign_in
      copy = cookies.to_hash
      sign_in(browser: other)

      delete settings_sessions_path
      expect(response).to redirect_to(settings_account_path)

      expect(signed_in?).to be(true)
      expect(signed_in?(other)).to be(false)
      thief = open_session
      copy.each { |name, value| thief.cookies[name] = value }
      expect(signed_in?(thief)).to be(false)
    end

    it "ends the others with a changed password" do
      sign_in
      sign_in(browser: other)
      _, raw = UserToken.issue!(purpose: "reset_password", user: user, email: "me@example.com")

      patch settings_update_current_password_path,
            params: { current_password: "oldsecret", password: "newsecret", password_confirmation: "newsecret" }

      expect(signed_in?).to be(true)
      expect(signed_in?(other)).to be(false)
      expect(UserToken.find_usable(raw)).to be_nil
    end

    it "ends all with a reset, also with the same password", :aggregate_failures do
      sign_in
      token, = ApiToken.issue!(user: user, name: "tool")
      _, raw = UserToken.issue!(purpose: "reset_password", user: user, email: "me@example.com")

      other.patch password_path, params: { token: raw, password: "oldsecret", password_confirmation: "oldsecret" }

      expect(other.flash[:notice]).to include("API tokens", "mailbox password")
      expect(signed_in?).to be(false)
      expect(token.reload.revoked_at).to be_nil
    end
  end

  describe "a session that ended while the request ran" do
    let(:reviewer) { create(:agentic_reviewer, user: user) }
    let(:identity) { create(:identity, user: user, email: "me@example.com", refresh_token: "r") }

    before do
      create(:user_feature, user: user, feature: "agentic_reviews")
      sign_in
    end

    {
      "signing out the others" => -> { delete settings_sessions_path },
      "the password" => -> { patch settings_update_current_password_path, params: { current_password: "oldsecret", password: "newsecret", password_confirmation: "newsecret" } },
      "the mailbox password" => -> { patch settings_mailbox_path, params: { password: "mail secret one", password_confirmation: "mail secret one" } },
      "a generated mailbox password" => -> { post generate_settings_mailbox_path },
      "a new token" => -> { post settings_api_tokens_path, params: { name: "late" } },
      "a token to revoke" => -> { delete settings_api_token_path(user.api_tokens.user_tokens.first) },
      "a new reviewer token" => -> { post settings_agentic_reviewer_tokens_path(reviewer), params: { name: "late" } },
      "a reviewer to disable" => -> { post disable_settings_agentic_reviewer_path(reviewer) },
      "an authorization to revoke" => -> { delete settings_send_auth_path(identity_id: identity.id) },
      "a new address" => -> { post settings_emails_path, params: { email: "new@example.com", name: "New" } },
      "a new name" => -> { post settings_emails_path, params: { email: "me@example.com", name: "New" } },
      "the primary address" => -> { post primary_settings_email_path(user.person.aliases.find_by!(name: "Second")) },
      "a removed name" => -> { delete settings_email_path(user.person.aliases.find_by!(name: "Second")) },
      "deleting the account" => -> { post settings_deletion_path, params: { confirmation: "DELETE" } }
    }.each do |name, request|
      it "changes nothing: #{name}", :aggregate_failures do
        create(:alias, user: user, person: user.person, name: "Second", email: "me@example.com", verified_at: 1.day.ago)
        ApiToken.issue!(user: user, name: "tool")
        Mailbox.grant!(user: user, login: "owner")
        reviewer
        identity
        state = -> { [ User, Alias, Identity, ApiToken, UserToken, Mailbox, Person, AgenticReviewer ].map { |model| model.order(:id).map { |row| row.attributes.except("updated_at", "session_generation") } } }
        before = state.call
        before_the_lock { User.where(id: user.id).update_all("session_generation = session_generation + 1") }

        instance_exec(&request)

        expect(response).to redirect_to(new_session_path)
        expect(flash[:alert]).to include("session has ended")
        expect(session[:user_id]).to be_nil
        expect(state.call).to eq(before)
      end
    end

    it "does not add an address with an open link" do
      _, raw = UserToken.issue!(purpose: "add_alias", user: user, email: "new@example.com", metadata: { name: "New" }.to_json)
      before_the_lock { User.where(id: user.id).update_all("session_generation = session_generation + 1") }

      post verification_path, params: { token: raw }

      expect(response).to redirect_to(new_session_path)
      expect(Alias.by_email("new@example.com")).to be_empty
      expect(UserToken.find_usable(raw)).to be_present
    end
  end

  describe "a session that ended at Google" do
    let!(:identity) { create(:identity, user: user, uid: "mine", email: "me@example.com") }

    %w[link=1 send=1].each do |mode|
      it "neither signs in nor changes something: #{mode}", :aggregate_failures do
        create(:user_feature, user: user, feature: "email_sending")
        sign_in
        mock_google_oauth(uid: "mine", email: "me@example.com",
                          credentials: { token: "a", refresh_token: "r", scope: OAuth::Scopes::SEND })
        post "/auth/google_oauth2?#{mode}"
        user.update_columns(session_generation: 1)

        expect { follow_redirect! }.not_to change { [ User.count, Identity.count, Identity.with_stored_tokens.count ] }

        expect(response).to redirect_to(new_session_path)
        expect(signed_in?).to be(false)
      end
    end

    it "does not sign in with a login that was disconnected meanwhile" do
      mock_google_oauth(uid: "mine", email: "me@example.com")
      allow(User).to receive(:active).and_wrap_original do |original|
        Identity.where(id: identity.id).delete_all
        original.call
      end

      post "/auth/google_oauth2"
      follow_redirect!

      expect(response).to redirect_to(new_session_path)
      expect(session[:user_id]).to be_nil
    end
  end

  it "signs in only with an address that is verified" do
    create(:alias, user: user, person: user.person, email: "old@example.com", verified_at: nil)
    post session_path, params: { email: "old@example.com", password: "oldsecret" }
    expect(response).to have_http_status(:forbidden)
    expect(session[:user_id]).to be_nil
  end
end
