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

  def state
    [ User, Alias, Identity, ApiToken, UserToken, Mailbox, MailboxAddress, Person, AgenticReviewer ].map do |model|
      model.order(:id).map { |row| row.attributes.except("updated_at", "session_generation") }
    end
  end

  def confirm(password: "oldsecret")
    post settings_confirmation_path, params: { password: password }
  end

  def return_from_google(mode, uid: "mine", email: "me@example.com")
    mock_google_oauth(uid: uid, email: email, credentials: { token: "a", refresh_token: "r", scope: OAuth::Scopes::SEND })
    post "/auth/google_oauth2?#{mode}"
    follow_redirect!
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

  it "signs in with an address that also has names without an account" do
    create(:alias, user: nil, person: user.person, name: "Archive", email: "work@example.com")
    create(:alias, user: user, person: user.person, name: "Unverified", email: "work@example.com", verified_at: nil)
    create(:alias, user: user, person: user.person, name: "Current", email: "work@example.com", verified_at: 1.day.ago)
    sign_in(email: "work@example.com")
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
            params: { password: "newsecret", password_confirmation: "newsecret" }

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
      "the password" => -> { patch settings_update_current_password_path, params: { password: "newsecret", password_confirmation: "newsecret" } },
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
        before = state
        before_the_lock { User.where(id: user.id).update_all("session_generation = session_generation + 1") }

        instance_exec(&request)

        expect(response).to redirect_to(new_session_path)
        expect(flash[:alert]).to include("session has ended")
        expect(session[:user_id]).to be_nil
        expect(state).to eq(before)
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

    it "stores no authorization to send when the feature is removed meanwhile", :aggregate_failures do
      create(:user_feature, user: user, feature: "email_sending")
      sign_in
      before_the_lock { ActiveRecord::Base.connection.raw_connection.exec("DELETE FROM user_features") }

      expect { return_from_google("send=1") }.not_to change { [ Identity.with_stored_tokens.count, AccessMail.count ] }

      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to eq("Not authorized.")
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

  describe "confirming" do
    before do
      create(:user_feature, user: user, feature: "email_sending")
      Mailbox.grant!(user: user, login: "owner")
      sign_in
    end

    {
      "the password" => [ -> { patch settings_update_current_password_path, params: { password: "newsecret", password_confirmation: "newsecret" } }, "/settings/password" ],
      "the mailbox password" => [ -> { patch settings_mailbox_path, params: { password: "mail secret one", password_confirmation: "mail secret one" } }, "/settings/mailbox" ],
      "a generated mailbox password" => [ -> { post generate_settings_mailbox_path }, "/settings/mailbox" ],
      "a new address" => [ -> { post settings_emails_path, params: { email: "new@example.com", name: "New" } }, "/settings/account" ],
      "a new Google login" => [ -> { return_from_google("link=1", uid: "new", email: "new@example.com") }, "/settings/account" ],
      "sending with a new login" => [ -> { return_from_google("send=1", uid: "new", email: "me@example.com") }, "/settings/account" ],
      "sending with a login whose address is not verified" => [ -> { return_from_google("send=1", uid: "removed", email: "removed@example.com") }, "/settings/account" ],
      "deleting the account" => [ -> { post settings_deletion_path, params: { confirmation: "DELETE" } }, "/settings/deletion" ]
    }.each do |name, (request, page)|
      it "is needed for #{name}", :aggregate_failures do
        create(:identity, user: user, uid: "removed", email: "removed@example.com")
        before = state

        travel 11.minutes do
          instance_exec(&request)
          expect(response).to redirect_to(settings_confirmation_path)
          expect(state).to eq(before)

          confirm
          expect(response).to redirect_to(page)
          instance_exec(&request)
          expect(response).not_to redirect_to(settings_confirmation_path)
          expect(state).not_to eq(before)
        end
      end
    end

    it "is not needed for sending with a connected login and a verified address" do
      identity = create(:identity, user: user, uid: "mine", email: "me@example.com")
      travel 11.minutes do
        return_from_google("send=1")
        expect(response).to redirect_to(settings_account_path)
        expect(identity.reload.refresh_token).to eq("r")
      end
    end

    it "is not needed for another name of a verified address and for tokens" do
      travel 11.minutes do
        post settings_emails_path, params: { email: "me@example.com", name: "Another" }
        post settings_api_tokens_path, params: { name: "tool" }
      end
      expect(user.aliases.pluck(:name)).to include("Another")
      expect(user.api_tokens.count).to eq(1)
    end

    it "is over after 10 minutes, a renewed session does not extend it" do
      travel(9.minutes) { delete settings_sessions_path }
      travel 11.minutes do
        post generate_settings_mailbox_path
        expect(response).to redirect_to(settings_confirmation_path)
      end
    end

    it "is not extended by a changed password" do
      travel(9.minutes) { patch settings_update_current_password_path, params: { password: "newsecret", password_confirmation: "newsecret" } }
      travel 11.minutes do
        post generate_settings_mailbox_path
        expect(response).to redirect_to(settings_confirmation_path)
      end
    end

    it "works with a connected Google login" do
      create(:identity, user: user, uid: "mine", email: "me@example.com")
      travel 11.minutes do
        get settings_confirmation_path(from: "mailbox")
        expect(response.body).to include("Confirm with Google")
        return_from_google("confirm=1")
        expect(response).to redirect_to(settings_mailbox_path)
        post generate_settings_mailbox_path
        expect(response).to have_http_status(:ok)
      end
    end

    it "refuses the login of somebody else and one that is not connected", :aggregate_failures do
      create(:identity, uid: "theirs", email: "other@example.com")
      travel 11.minutes do
        %w[theirs unknown].each do |uid|
          before = state
          return_from_google("confirm=1", uid: uid, email: "#{uid}@example.com")
          expect(response).to redirect_to(settings_confirmation_path)
          expect(state).to eq(before)
          expect(session[:user_id]).to eq(user.id)
          post generate_settings_mailbox_path
          expect(response).to redirect_to(settings_confirmation_path)
        end
      end
    end

    it "does not sign in when the session ended at Google" do
      create(:identity, user: user, uid: "mine", email: "me@example.com")
      user.update_columns(session_generation: 1)
      return_from_google("confirm=1")
      expect(response).to redirect_to(new_session_path)
      expect(signed_in?).to be(false)
    end

    it "limits wrong passwords for the account, not signing in", :aggregate_failures do
      travel 11.minutes do
        10.times { confirm(password: "wrong") }
        expect(flash[:alert]).to eq("The password is wrong.")
        confirm
        expect(response).to redirect_to(settings_confirmation_path)
        expect(flash[:alert]).to include("Too many wrong passwords")

        sign_in
        post generate_settings_mailbox_path
        expect(response).to have_http_status(:ok)
      end
      travel 27.minutes do
        confirm
        expect(response).to redirect_to(settings_account_path)
      end
    end
  end

  describe "disconnecting a Google login" do
    let!(:identity) { create(:identity, user: user, uid: "mine", email: "me@example.com", refresh_token: "r") }
    let(:draft) { create(:outgoing_draft, user: user, identity: identity, sender_alias: address) }

    before do
      allow(OAuth::GoogleHttp).to receive(:post_form)
      sign_in
    end

    it "deletes and revokes the grant, keeps the address and the drafts", :aggregate_failures do
      draft
      sent = create(:outgoing_draft, user: user, identity: identity, sender_alias: address, status: "sent")
      other = open_session
      sign_in(browser: other)

      delete settings_identity_path(identity)

      expect(response).to redirect_to(settings_account_path)
      expect(flash[:notice]).to include("me@example.com is still on your account")
      expect(Identity.exists?(identity.id)).to be(false)
      expect(OAuth::GoogleHttp).to have_received(:post_form).with(Identity::REVOKE_URL, token: "r")
      expect(user.verified_address?("me@example.com")).to be(true)
      expect(draft.reload).to be_idle
      expect(sent.reload.identity_id).to be_nil
      expect(signed_in?).to be(true)
      expect(signed_in?(other)).to be(false)
      get draft_path(draft)
      expect(response).to have_http_status(:ok)

      create(:user_feature, user: user, feature: "email_sending")
      create(:identity, user: user, uid: "again", email: "me@example.com", refresh_token: "new")
      expect(draft.send_identity!.uid).to eq("again")
    end

    it "works when Google does not answer" do
      allow(OAuth::GoogleHttp).to receive(:post_form).and_raise(Net::ReadTimeout)
      delete settings_identity_path(identity)
      expect(response).to redirect_to(settings_account_path)
      expect(Identity.exists?(identity.id)).to be(false)
    end

    it "needs a confirmation and ends it" do
      travel(11.minutes) { delete settings_identity_path(identity) }
      expect(response).to redirect_to(settings_confirmation_path)
      expect(Identity.exists?(identity.id)).to be(true)

      delete settings_identity_path(identity)
      expect(Identity.exists?(identity.id)).to be(false)
      patch settings_update_current_password_path, params: { password: "newsecret", password_confirmation: "newsecret" }
      expect(response).to redirect_to(settings_confirmation_path)
    end

    it "keeps the last way to sign in" do
      user.update_columns(password_digest: nil)
      return_from_google("")
      delete settings_identity_path(identity)
      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to include("only way to sign in")
      expect(Identity.exists?(identity.id)).to be(true)

      second = create(:identity, user: user, uid: "second")
      delete settings_identity_path(identity)
      expect(user.identities).to contain_exactly(second)
    end

    it "does not count a password without a verified address" do
      address.update_columns(verified_at: nil)
      delete settings_identity_path(identity)
      expect(Identity.exists?(identity.id)).to be(true)
    end

    it "does not touch the login of somebody else" do
      other = create(:identity)
      delete settings_identity_path(other)
      expect(response).to have_http_status(:not_found)
      expect(Identity.exists?(other.id)).to be(true)
    end
  end

  describe "removing an address" do
    let!(:work) { create(:alias, user: user, person: user.person, name: "Owner", email: "work@example.com", verified_at: 1.day.ago) }
    let(:other_name) { create(:alias, user: user, person: user.person, name: "O.", email: "Work@example.com ", verified_at: 1.day.ago) }

    before do
      allow(OAuth::GoogleHttp).to receive(:post_form)
      sign_in
    end

    it "removes all its names, keeps the used ones on the profile", :aggregate_failures do
      message = create(:message, sender: work, sender_person_id: user.person_id)
      other_name
      browser = open_session
      sign_in(browser: browser)

      delete address_settings_email_path(other_name)

      expect(flash[:notice]).to include("work@example.com was removed")
      expect(Alias.exists?(other_name.id)).to be(false)
      expect(work.reload).to have_attributes(person_id: user.person_id, user_id: nil, verified_at: nil)
      expect(message.reload.sender).to eq(work)
      expect(Alias.claimed_by_other?("work@example.com", create(:user))).to be(true)
      expect(signed_in?).to be(true)
      expect(response.body).to include("work@example.com")
      expect(signed_in?(browser)).to be(false)
      delete session_path
      post session_path, params: { email: "work@example.com", password: "oldsecret" }
      expect(session[:user_id]).to be_nil
    end

    it "ends the open links to it, also when it is added again", :aggregate_failures do
      _, reset = UserToken.issue!(purpose: "reset_password", user: user, email: "work@example.com")
      _, add = UserToken.issue!(purpose: "add_alias", user: user, email: "work@example.com")
      _, stays = UserToken.issue!(purpose: "reset_password", user: user, email: "me@example.com")

      delete address_settings_email_path(work)
      create(:alias, user: user, person: user.person, email: "work@example.com", verified_at: Time.current)

      expect(UserToken.find_usable(reset)).to be_nil
      expect(UserToken.find_usable(add)).to be_nil
      expect(UserToken.find_usable(stays)).to be_present
      get edit_password_path(token: reset)
      expect(response).to redirect_to(new_password_path)
    end

    it "makes the address that was verified first the primary one" do
      newer = create(:alias, user: user, person: user.person, email: "newer@example.com", verified_at: 1.hour.ago)
      expect(user.person.reload.default_alias).to eq(address)
      create(:message, sender: address, sender_person_id: user.person_id)

      delete address_settings_email_path(address)

      expect(user.person.reload.default_alias).to eq(work)
      expect(flash[:notice]).to include("Your primary address is work@example.com now")
      expect(newer.reload.verified_at).to be_present
    end

    it "revokes the authorization to send, the Google login stays", :aggregate_failures do
      identity = create(:identity, user: user, email: "work@example.com", refresh_token: "r")
      mine = create(:identity, user: user, email: "me@example.com", refresh_token: "mine")

      delete address_settings_email_path(work)

      expect(flash[:notice]).to include("Google login with this address is still connected")
      expect(identity.reload.refresh_token).to be_nil
      expect(mine.reload.refresh_token).to eq("mine")
      expect(OAuth::GoogleHttp).to have_received(:post_form).once.with(Identity::REVOKE_URL, token: "r")
    end

    it "refuses the last verified address and one that is not verified", :aggregate_failures do
      archive = create(:alias, person: user.person, email: "archive@example.com")
      delete address_settings_email_path(archive)
      expect(flash[:alert]).to include("not a verified address")
      delete address_settings_email_path(work)
      delete address_settings_email_path(address)
      expect(flash[:alert]).to include("last verified address")
      expect(user.verified_address?("me@example.com")).to be(true)
    end

    it "refuses an address of an unsent draft and links to it" do
      sent = create(:outgoing_draft, user: user, sender_alias: work, status: "sent")
      draft = create(:outgoing_draft, user: user, sender_alias: work, status: "sending")

      delete address_settings_email_path(work)
      expect(user.verified_address?("work@example.com")).to be(true)
      follow_redirect!
      expect(response.body).to include(%(href="#{draft_path(draft)}"))

      draft.delete
      delete address_settings_email_path(work)
      expect(work.reload.verified_at).to be_nil
      expect(sent.reload.sender_alias).to eq(work)
    end

    it "refuses it without another way to sign in" do
      user.update_columns(password_digest: nil)
      allow_any_instance_of(ApplicationController).to receive(:session_current?).and_return(true)
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(user)
      delete address_settings_email_path(work)
      expect(flash[:alert]).to include("no way to sign in")
      expect(work.reload.verified_at).to be_present
    end

    it "needs a confirmation" do
      travel(11.minutes) { delete address_settings_email_path(work) }
      expect(response).to redirect_to(settings_confirmation_path)
      expect(work.reload.verified_at).to be_present
    end

    it "removes a single name without a confirmation", :aggregate_failures do
      other_name
      travel 11.minutes do
        delete settings_email_path(other_name)
        expect(Alias.exists?(other_name.id)).to be(false)
        expect(signed_in?).to be(true)
        delete settings_email_path(work)
        expect(flash[:alert]).to include("only name of a verified address")
      end
    end

    it "keeps a single name that a draft uses" do
      other_name
      create(:outgoing_draft, user: user, sender_alias: other_name)
      delete settings_email_path(other_name)
      expect(flash[:alert]).to include("draft uses")
      expect(Alias.exists?(other_name.id)).to be(true)
    end

    it "needs a confirmation to make another address the primary one, not for a name", :aggregate_failures do
      name = create(:alias, user: user, person: user.person, name: "Me", email: "ME@example.com", verified_at: 1.day.ago)
      travel 11.minutes do
        post primary_settings_email_path(name)
        expect(user.person.reload.default_alias).to eq(name)
        post primary_settings_email_path(work)
        expect(response).to redirect_to(settings_confirmation_path)
        expect(user.person.reload.default_alias).to eq(name)
        confirm
        post primary_settings_email_path(work)
        expect(user.person.reload.default_alias).to eq(work)
      end
    end

    it "makes no draft with an address that was removed meanwhile" do
      create(:user_feature, user: user, feature: "email_sending")
      identity = create(:identity, user: user, email: "work@example.com", refresh_token: "r")
      creator = Drafts::Creator.new(user: user, reply_to_message: create(:message))
      allow(creator).to receive(:quoted) { identity.take_grant! && "" }
      expect { creator.call }.to raise_error(Drafts::Creator::NoSendIdentity)
      expect(user.outgoing_drafts).to be_empty
    end
  end

  it "tells an account without a verified address to add one" do
    sign_in
    address.update_columns(verified_at: nil)
    get settings_account_path
    expect(response.body).to include("has no verified address")
  end

  it "signs in only with an address that is verified" do
    create(:alias, user: user, person: user.person, email: "old@example.com", verified_at: nil)
    post session_path, params: { email: "old@example.com", password: "oldsecret" }
    expect(response).to have_http_status(:forbidden)
    expect(session[:user_id]).to be_nil
  end
end
