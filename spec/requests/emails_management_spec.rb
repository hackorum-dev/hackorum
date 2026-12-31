require 'rails_helper'

RSpec.describe 'Emails management', type: :request do
  include ActiveJob::TestHelper

  before { clear_enqueued_jobs && ActionMailer::Base.deliveries.clear }

  def sign_in(email:, password: 'secret')
    post session_path, params: { email: email, password: password }
  end

  def attach_verified_alias(user, email:, primary: true)
    al = create(:alias, user: user, email: email)
    if primary && user.person&.default_alias_id.nil?
      user.person.update!(default_alias_id: al.id)
    end
    Alias.by_email(email).update_all(verified_at: Time.current)
    al
  end

  def extract_raw_token_from_mailer(mail = ActionMailer::Base.deliveries.last)
    expect(mail).to be_present
    url = mail.body.encoded[%r{https?://[^\s]+}]
    Rack::Utils.parse_query(URI.parse(url).query)['token']
  end

  describe 'add_alias verification security' do
    it 'names the action, email and requesting account in the verification mail (including primary email fallback)' do
      user = create(:user, username: 'alice_dev', password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(user, email: 'alice@example.com')
      sign_in(email: 'alice@example.com')

      post settings_emails_path, params: { email: 'alice-work@example.com', name: 'Alice Work' }
      mail = ActionMailer::Base.deliveries.last
      expect(mail.subject).to match(/adding this email/i)
      expect(mail.body.encoded).to include('alice_dev')
      expect(mail.body.encoded).to include('alice-work@example.com')
      expect(mail.body.encoded).to match(/signed in as alice_dev/i)
      expect(mail.body.encoded).to match(/1 hour/i)
      expect(mail.body.encoded).to match(/ignore this email/i)

      # Google-only user without username falls back to primary alias email
      google_user = create(:user, username: nil)
      attach_verified_alias(google_user, email: 'google-only@example.com')
      token, raw = UserToken.issue!(purpose: 'add_alias', user: google_user, email: 'extra@example.com', ttl: 1.hour)
      fallback_mail = UserMailer.verification_email(token, raw)
      expect(fallback_mail.body.encoded).to include('google-only@example.com')
      expect(fallback_mail.body.encoded).to include('extra@example.com')
    end

    it 'blocks anonymous GET and POST /verify from moving a victim alias to an attacker account' do
      attacker = create(:user, username: 'attacker', password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(attacker, email: 'attacker@example.com')
      victim_alias = create(:alias, email: 'victim@example.com', name: 'Victim Archive', user: nil)
      victim_person_id = victim_alias.person_id

      sign_in(email: 'attacker@example.com')
      post settings_emails_path, params: { email: 'victim@example.com' }
      raw = extract_raw_token_from_mailer

      # Simulate logged-out victim or mail scanner opening the link
      delete session_path

      get verification_path(token: raw)
      expect(response).to redirect_to(verification_path)
      expect(response.headers['Cache-Control']).to eq('no-store')
      expect(response.headers['Referrer-Policy']).to eq('no-referrer')

      follow_redirect!
      expect(response).to redirect_to(new_session_path)
      expect(flash[:notice]).not_to include('attacker')
      expect(flash[:notice]).not_to include('victim@example.com')

      # Sign-in page shows neutral prompt without naming account or email
      follow_redirect!
      expect(response.body).to include('existing account')
      expect(response.body).to include('Cancel pending verification')
      expect(response.body).not_to include('attacker')
      expect(response.body).not_to include('victim@example.com')

      # Anonymous POST /verify also fails without mutating anything
      post verification_path, params: { token: raw }
      expect(response).to redirect_to(new_session_path)

      victim_alias.reload
      expect(victim_alias.user_id).to be_nil
      expect(victim_alias.person_id).to eq(victim_person_id)
      expect(victim_alias.verified_at).to be_nil
      expect(UserToken.find_usable(raw)).to be_present
    end

    it 'rejects GET and POST /verify when logged in as a different user without consuming the token or leaking the owner' do
      token_user = create(:user, username: 'secret_owner', password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(token_user, email: 'token-user@example.com')

      other_user = create(:user, username: 'other_user', password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(other_user, email: 'other@example.com')

      target_alias = create(:alias, email: 'target@example.com', user: nil)
      token, raw = UserToken.issue!(purpose: 'add_alias', user: token_user, email: 'target@example.com', ttl: 1.hour)

      sign_in(email: 'other@example.com')

      get verification_path(token: raw)
      follow_redirect!
      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to eq(VerificationsController::DIFFERENT_USER_ALERT)
      expect(flash[:alert]).not_to include('secret_owner')
      expect(session[:pending_verification_token]).to be_nil

      post verification_path, params: { token: raw }
      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to eq(VerificationsController::DIFFERENT_USER_ALERT)

      expect(target_alias.reload.user_id).to be_nil
      expect(UserToken.find_usable(raw)).to eq(token)
    end
  end

  describe 'signed-out add_alias sign-in bounce (password and Google OAuth)' do
    it 'bounces signed-out owner through password sign-in and completes on POST /verify' do
      user = create(:user, username: 'owner_pw', password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(user, email: 'me@example.com')

      sign_in(email: 'me@example.com')
      post settings_emails_path, params: { email: 'new-address@example.com', name: 'My New Name' }
      expect(response).to redirect_to(settings_account_path)
      raw = extract_raw_token_from_mailer

      # Also issue a pending register token for the same address to verify cross-purpose invalidation
      reg_tok, = UserToken.issue!(purpose: 'register', email: 'new-address@example.com', ttl: 24.hours)

      delete session_path

      get verification_path(token: raw)
      follow_redirect!
      expect(response).to redirect_to(new_session_path)

      # Sign in as owner -> redirected back to GET /verify confirmation page
      sign_in(email: 'me@example.com')
      expect(response).to redirect_to(verification_path)

      follow_redirect!
      expect(response).to have_http_status(:ok)
      expect(response.headers['Cache-Control']).to eq('no-store')
      expect(response.headers['Referrer-Policy']).to eq('same-origin')
      expect(response.body).to include('new-address@example.com')
      expect(response.body).to include('My New Name')
      expect(response.body).to include('owner_pw')

      # Alias is NOT added yet before POST
      expect(Alias.by_email('new-address@example.com')).to be_empty

      post verification_path, params: { token: raw }
      expect(response).to redirect_to(settings_account_path)
      expect(flash[:notice]).to eq('Email added and verified.')

      new_alias = Alias.by_email('new-address@example.com').where(user_id: user.id).first
      expect(new_alias).to be_present
      expect(new_alias.name).to eq('My New Name')
      expect(new_alias.verified_at).to be_present
      expect(reg_tok.reload).to be_consumed
      expect(UserToken.find_usable(raw)).to be_nil

      # Can now log in with the newly added email
      delete session_path
      sign_in(email: 'new-address@example.com')
      expect(response).to redirect_to(root_path)
    end

    it 'bounces signed-out Google user through existing Google identity and blocks auto-signup for unlinked Google email' do
      owner = create(:user, username: 'g_owner', password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(owner, email: 'owner@gmail.com')
      Identity.create!(user: owner, provider: 'google_oauth2', uid: 'uid-owner', email: 'owner@gmail.com')

      token, raw = UserToken.issue!(
        purpose: 'add_alias',
        user: owner,
        email: 'second@gmail.com',
        ttl: 1.hour,
        metadata: { name: 'Second Gmail' }.to_json
      )

      # Signed out: open add_alias link -> bounced to sign-in
      get verification_path(token: raw)
      follow_redirect!
      expect(response).to redirect_to(new_session_path)
      follow_redirect!
      expect(response.body).to include('/auth/google_oauth2?existing_only=1')

      # Visitor picks Continue with Google using the unclaimed email being added -> must NOT create a new account
      mock_google_oauth(uid: 'uid-second', email: 'second@gmail.com')
      expect {
        post '/auth/google_oauth2?existing_only=1'
        follow_redirect!
      }.not_to change { [ User.count, Identity.count, Alias.count ] }

      expect(response).to redirect_to(new_session_path)
      expect(session[:user_id]).to be_nil
      expect(token.reload).not_to be_consumed
      expect(flash[:alert]).to match(/existing account/i)

      # Now sign in with the existing linked Google account -> returns to GET /verify -> POST completes
      mock_google_oauth(uid: 'uid-owner', email: 'owner@gmail.com')
      post '/auth/google_oauth2?existing_only=1'
      follow_redirect!
      expect(response).to redirect_to(verification_path)

      follow_redirect!
      expect(response).to have_http_status(:ok)
      expect(response.body).to include('second@gmail.com')

      post verification_path, params: { token: raw }
      expect(response).to redirect_to(settings_account_path)
      expect(Alias.by_email('second@gmail.com').where(user_id: owner.id)).to exist
      expect(token.reload).to be_consumed
    end

    it 'rejects signed-out add_alias bounce when the visitor signs in as a different user' do
      owner = create(:user, username: 'real_owner', password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(owner, email: 'real-owner@example.com')
      other = create(:user, username: 'other_signer', password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(other, email: 'other-signer@example.com')

      token, raw = UserToken.issue!(purpose: 'add_alias', user: owner, email: 'bounced@example.com', ttl: 1.hour)

      get verification_path(token: raw)
      follow_redirect!
      expect(response).to redirect_to(new_session_path)

      sign_in(email: 'other-signer@example.com')
      expect(response).to redirect_to(verification_path)
      follow_redirect!
      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to eq(VerificationsController::DIFFERENT_USER_ALERT)
      expect(token.reload).not_to be_consumed
      expect(Alias.by_email('bounced@example.com')).to be_empty
    end

    it 'does not create a new account when the add_alias token expires during Google OAuth (including after cross-tab session clear)' do
      owner = create(:user, username: 'expiry_owner')
      attach_verified_alias(owner, email: 'expiry-owner@example.com')
      token, raw = UserToken.issue!(purpose: 'add_alias', user: owner, email: 'expiring@gmail.com', ttl: 1.hour)

      get verification_path(token: raw)
      follow_redirect!
      expect(response).to redirect_to(new_session_path)

      # Start Google OAuth while token is still valid, then advance time past expiry before callback returns
      mock_google_oauth(uid: 'uid-expiring', email: 'expiring@gmail.com')
      post '/auth/google_oauth2?existing_only=1'
      callback = response.location

      travel 2.hours do
        expect {
          get callback
        }.not_to change { [ User.count, Identity.count, Alias.count ] }

        expect(response).to redirect_to(new_session_path)
        expect(session[:user_id]).to be_nil
        expect(session[:pending_verification_token]).to be_nil
        expect(session[:return_to_verify]).to be_nil
      end

      # Cross-tab case: start OAuth while valid, then after expiry another tab visits GET /session/new
      # (clearing session keys) before the first tab's callback carrying existing_only=1 returns
      token2, raw2 = UserToken.issue!(purpose: 'add_alias', user: owner, email: 'crosstab@gmail.com', ttl: 1.hour)
      get verification_path(token: raw2)
      follow_redirect!
      expect(response).to redirect_to(new_session_path)

      mock_google_oauth(uid: 'uid-crosstab', email: 'crosstab@gmail.com')
      post '/auth/google_oauth2?existing_only=1'
      callback2 = response.location

      travel 2.hours do
        # Tab 2 visits GET /session/new -> clears stale session keys
        get new_session_path
        expect(session[:pending_verification_token]).to be_nil
        expect(session[:return_to_verify]).to be_nil

        # Tab 1's OAuth callback returns -> STILL no signup
        expect {
          get callback2
        }.not_to change { [ User.count, Identity.count, Alias.count ] }

        expect(response).to redirect_to(new_session_path)
        expect(session[:user_id]).to be_nil
        expect(token2.reload).not_to be_consumed
      end
    end

    it 'allows normal Google signup after explicit cancellation via DELETE /verify' do
      owner = create(:user, username: 'cancel_owner')
      attach_verified_alias(owner, email: 'cancel-owner@example.com')
      token, raw = UserToken.issue!(purpose: 'add_alias', user: owner, email: 'brandnew@gmail.com', ttl: 1.hour)

      get verification_path(token: raw)
      follow_redirect!
      expect(response).to redirect_to(new_session_path)

      delete verification_path
      expect(response).to redirect_to(new_session_path)
      expect(session[:pending_verification_token]).to be_nil
      expect(session[:return_to_verify]).to be_nil
      expect(token.reload).not_to be_consumed

      follow_redirect!
      expect(response.body).not_to include('existing_only=1')

      mock_google_oauth(uid: 'uid-fresh', email: 'brandnew@gmail.com')
      expect {
        post '/auth/google_oauth2'
        follow_redirect!
      }.to change(User, :count).by(1)
        .and change(Identity, :count).by(1)

      expect(response).to redirect_to(root_path)
      # Consumed by Google signup
      expect(token.reload).to be_consumed
    end
  end

  describe 'existing settings/emails branches and alias verification' do
    it 'rejects malformed emails' do
      user = create(:user, password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(user, email: 'me@example.com')
      sign_in(email: 'me@example.com')

      expect {
        post settings_emails_path, params: { email: 'not an email', name: 'X' }
      }.not_to change(UserToken, :count)
      expect(response).to redirect_to(settings_account_path)
    end

    it 'blocks adding an email owned by another user' do
      other = create(:user)
      attach_verified_alias(other, email: 'taken@example.com')

      user = create(:user, password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(user, email: 'me2@example.com')

      sign_in(email: 'me2@example.com')
      expect {
        post settings_emails_path, params: { email: 'taken@example.com' }
      }.not_to change { UserToken.count }
      expect(response).to redirect_to(settings_account_path)
    end

    it 'attaches all matching aliases when the email exists multiple times' do
      user = create(:user, password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(user, email: 'me-multi@example.com')

      create(:alias, email: 'multi@example.com', name: 'Old One')
      create(:alias, email: 'multi@example.com', name: 'Older One')

      sign_in(email: 'me-multi@example.com')

      post settings_emails_path, params: { email: 'multi@example.com' }
      expect(response).to redirect_to(settings_account_path)

      raw = extract_raw_token_from_mailer
      get verification_path(token: raw)
      follow_redirect!
      expect(response).to have_http_status(:ok)

      post verification_path, params: { token: raw }
      expect(response).to redirect_to(settings_account_path)

      aliases = Alias.by_email('multi@example.com')
      expect(aliases.count).to eq(2)
      expect(aliases.pluck(:user_id).uniq).to eq([ user.id ])
      expect(aliases.where(verified_at: nil)).to be_empty
    end

    it 'refuses GET and POST /verify for add_alias without consuming when email becomes claimed meanwhile' do
      user = create(:user, password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(user, email: 'me-claim@example.com')
      sign_in(email: 'me-claim@example.com')

      post settings_emails_path, params: { email: 'later-claimed@example.com', name: 'Later' }
      raw = extract_raw_token_from_mailer

      other = create(:user)
      attach_verified_alias(other, email: 'later-claimed@example.com')

      get verification_path(token: raw)
      follow_redirect!
      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to eq(VerificationsController::EMAIL_CLAIMED_ADD_ALIAS_ALERT)
      expect(UserToken.find_usable(raw)).to be_present

      post verification_path, params: { token: raw }
      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to eq(VerificationsController::EMAIL_CLAIMED_ADD_ALIAS_ALERT)
      expect(UserToken.find_usable(raw)).to be_present
    end

    it 'requires name when adding a completely new email' do
      user = create(:user, password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(user, email: 'me@example.com')

      sign_in(email: 'me@example.com')

      expect {
        post settings_emails_path, params: { email: 'brand-new@example.com' }
      }.not_to change { UserToken.count }

      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to match(/provide a display name/)
    end

    it 'requires name when email is already verified by user' do
      user = create(:user, password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(user, email: 'me@example.com')

      sign_in(email: 'me@example.com')

      expect {
        post settings_emails_path, params: { email: 'me@example.com' }
      }.not_to change { UserToken.count }

      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to match(/already verified/)
    end

    it 'creates alias directly without verification when email is already verified by user' do
      user = create(:user, password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(user, email: 'me@example.com')

      sign_in(email: 'me@example.com')

      expect {
        post settings_emails_path, params: { email: 'me@example.com', name: 'Alternative Name' }
      }.to change { Alias.by_email('me@example.com').count }.by(1)

      expect(UserToken.count).to eq(0)

      expect(response).to redirect_to(settings_account_path)
      expect(flash[:notice]).to eq('Alias added.')

      new_alias = Alias.by_email('me@example.com').find_by(name: 'Alternative Name')
      expect(new_alias).to be_present
      expect(new_alias.user_id).to eq(user.id)
      expect(new_alias.verified_at).to be_present
    end

    it 'creates additional alias with new name when associating existing aliases' do
      user = create(:user, password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(user, email: 'me@example.com')

      create(:alias, email: 'legacy@example.com', name: 'Old Name')

      sign_in(email: 'me@example.com')

      post settings_emails_path, params: { email: 'legacy@example.com', name: 'New Name' }
      expect(response).to redirect_to(settings_account_path)

      raw = extract_raw_token_from_mailer
      post verification_path, params: { token: raw }
      expect(response).to redirect_to(settings_account_path)

      aliases = Alias.by_email('legacy@example.com').where(user_id: user.id)
      expect(aliases.count).to eq(2)
      expect(aliases.pluck(:name)).to contain_exactly('Old Name', 'New Name')
    end

    it 'does not create duplicate alias when name matches existing' do
      user = create(:user, password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(user, email: 'me@example.com')

      create(:alias, email: 'legacy2@example.com', name: 'Existing Name')

      sign_in(email: 'me@example.com')

      post settings_emails_path, params: { email: 'legacy2@example.com', name: 'Existing Name' }
      expect(response).to redirect_to(settings_account_path)

      raw = extract_raw_token_from_mailer
      post verification_path, params: { token: raw }
      expect(response).to redirect_to(settings_account_path)

      aliases = Alias.by_email('legacy2@example.com').where(user_id: user.id)
      expect(aliases.count).to eq(1)
      expect(aliases.first.name).to eq('Existing Name')
    end

    it 're-renders the add_alias confirmation page on Deadlocked even when the session token is absent' do
      user = create(:user, username: 'deadlock_user', password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(user, email: 'deadlock@example.com')
      token, raw = UserToken.issue!(
        purpose: 'add_alias',
        user: user,
        email: 'retry-alias@example.com',
        ttl: 1.hour,
        metadata: { name: 'Retry Name' }.to_json
      )

      sign_in(email: 'deadlock@example.com')
      expect(session[:pending_verification_token]).to be_nil

      allow(EmailClaimLock).to receive(:with_lock).and_raise(ActiveRecord::Deadlocked.new('deadlock'))
      post verification_path, params: { token: raw }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.headers['Cache-Control']).to eq('no-store')
      expect(response.headers['Referrer-Policy']).to eq('same-origin')
      expect(flash[:alert]).to match(/try again/i)
      expect(response.body).to include('retry-alias@example.com')
      expect(response.body).to include(raw)
      expect(token.reload).not_to be_consumed

      allow(EmailClaimLock).to receive(:with_lock).and_call_original
      post verification_path, params: { token: raw }
      expect(response).to redirect_to(settings_account_path)
      expect(Alias.by_email('retry-alias@example.com').where(user_id: user.id)).to exist
      expect(token.reload).to be_consumed
    end
  end

  describe 'alias removal' do
    it 'allows removing alias with no messages' do
      user = create(:user, password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(user, email: 'me@example.com')
      secondary = create(:alias, user: user, person: user.person, email: 'other@example.com', name: 'Other', verified_at: Time.current, sender_count: 0)

      sign_in(email: 'me@example.com')

      expect {
        delete address_settings_email_path(secondary)
      }.to change { Alias.count }.by(-1)

      expect(response).to redirect_to(settings_account_path)
      expect(flash[:notice]).to include('other@example.com was removed')
      expect(Alias.find_by(id: secondary.id)).to be_nil
    end

    it 'blocks removing alias with sent messages' do
      user = create(:user, password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(user, email: 'me@example.com')
      secondary = create(:alias, user: user, person: user.person, email: 'other@example.com', name: 'Other', verified_at: Time.current, sender_count: 5)

      sign_in(email: 'me@example.com')

      expect {
        delete settings_email_path(secondary)
      }.not_to change { user.person.aliases.count }

      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to match(/draft uses/)
    end

    it 'blocks removing alias with CC mentions' do
      user = create(:user, password: 'secret', password_confirmation: 'secret')
      attach_verified_alias(user, email: 'me@example.com')
      secondary = create(:alias, user: user, person: user.person, email: 'other@example.com', name: 'Other', verified_at: Time.current, sender_count: 0)

      topic = create(:topic)
      message = create(:message, topic: topic)
      create(:mention, message: message, alias: secondary, person: user.person)

      sign_in(email: 'me@example.com')

      expect {
        delete settings_email_path(secondary)
      }.not_to change { user.person.aliases.count }

      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to match(/draft uses/)
    end

    it 'blocks removing primary alias' do
      user = create(:user, password: 'secret', password_confirmation: 'secret')
      primary = attach_verified_alias(user, email: 'me@example.com')

      sign_in(email: 'me@example.com')

      expect {
        delete settings_email_path(primary)
      }.not_to change { user.person.aliases.count }

      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to match(/primary alias/)
    end
  end
end
