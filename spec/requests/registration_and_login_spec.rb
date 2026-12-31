require 'rails_helper'

RSpec.describe 'Registration and Login', type: :request do
  include ActiveJob::TestHelper

  before { clear_enqueued_jobs && ActionMailer::Base.deliveries.clear }

  def extract_raw_token_from_mailer(mail = ActionMailer::Base.deliveries.last)
    expect(mail).to be_present
    url = mail.body.encoded[%r{https?://[^\s]+}]
    Rack::Utils.parse_query(URI.parse(url).query)['token']
  end

  def start_registration(email)
    post registration_path, params: { email: email }
    expect(response).to redirect_to(root_path)
    extract_raw_token_from_mailer
  end

  def open_verification_link(raw)
    get verification_path(token: raw)
    expect(response).to redirect_to(verification_path)
    expect(response.headers['Cache-Control']).to eq('no-store')
    expect(response.headers['Referrer-Policy']).to eq('no-referrer')
    follow_redirect!
  end

  describe 'starting registration (POST /registration)' do
    it 'issues only a register token without creating a user, person or username reservation' do
      expect {
        post registration_path, params: { email: ' NewUser@Example.com ' }
      }.to change(UserToken, :count).by(1)
        .and change(User, :count).by(0)
        .and change(Person, :count).by(0)
        .and change(NameReservation, :count).by(0)

      expect(response).to redirect_to(root_path)
      expect(flash[:notice]).to eq(RegistrationsController::NEUTRAL_NOTICE)

      token = UserToken.last
      expect(token.purpose).to eq('register')
      expect(token.user_id).to be_nil
      expect(token.email).to eq('newuser@example.com')
      expect(token.expires_at).to be_within(5.seconds).of(24.hours.from_now)

      mail = ActionMailer::Base.deliveries.last
      expect(mail.to).to eq([ 'newuser@example.com' ])
      expect(mail.subject).to match(/registration/i)
      expect(mail.body.encoded).to include('newuser@example.com')
      expect(mail.body.encoded).to match(/create a new Hackorum account/i)
      expect(mail.body.encoded).to match(/choose your username and password/i)
      expect(mail.body.encoded).to match(/24 hours/i)
      expect(mail.body.encoded).to match(/ignore this email/i)
    end

    it 'redirects invalid email back to GET /registration/new without creating records' do
      expect {
        post registration_path, params: { email: 'not-an-email' }
      }.not_to change(UserToken, :count)

      expect(response).to redirect_to(new_registration_path)
      expect(flash[:alert]).to match(/valid email/i)
    end

    it 'returns the exact same HTTP response for claimed and unclaimed emails without sending mail when claimed' do
      owner = create(:user, username: 'owner')
      create(:alias, email: 'taken@example.com', person: owner.person, user: owner, verified_at: Time.current)

      post registration_path, params: { email: 'unclaimed@example.com' }
      unclaimed_status = response.status
      unclaimed_location = response.location
      unclaimed_notice = flash[:notice]
      ActionMailer::Base.deliveries.clear

      expect {
        post registration_path, params: { email: 'taken@example.com' }
      }.not_to change(UserToken, :count)

      expect(response.status).to eq(unclaimed_status)
      expect(response.location).to eq(unclaimed_location)
      expect(flash[:notice]).to eq(unclaimed_notice)
      expect(ActionMailer::Base.deliveries).to be_empty
    end

    it 'returns the exact same neutral response and deletes the unsent token on mail delivery error' do
      owner = create(:user, username: 'owner2')
      create(:alias, email: 'taken2@example.com', person: owner.person, user: owner, verified_at: Time.current)

      post registration_path, params: { email: 'taken2@example.com' }
      claimed_status = response.status
      claimed_location = response.location
      claimed_notice = flash[:notice]

      allow(UserMailer).to receive(:verification_email).and_raise(Net::SMTPFatalError.new('550 boom'))

      expect {
        post registration_path, params: { email: 'failing@example.com' }
      }.not_to change(UserToken, :count)

      expect(response.status).to eq(claimed_status)
      expect(response.location).to eq(claimed_location)
      expect(flash[:notice]).to eq(claimed_notice)
    end

    it 'redirects GET /registration/resend to GET /registration/new and removes POST /registration/resend and resend links' do
      get '/registration/resend'
      expect(response).to redirect_to(new_registration_path)

      post '/registration/resend', params: { email: 'someone@example.com' }
      expect(response).to have_http_status(:not_found)

      get new_registration_path
      expect(response.body).not_to include('/registration/resend')

      get new_session_path
      expect(response.body).not_to include('/registration/resend')
    end
  end

  describe 'GET /verify safety against mail scanners and unsolicited registrations' do
    it 'never creates a user, attaches aliases, consumes the token, or signs in on GET /verify' do
      al = create(:alias, email: 'victim@example.com', user: nil)
      raw = start_registration('victim@example.com')

      # Mail scanner or victim GETs the verification link
      expect {
        get verification_path(token: raw)
      }.not_to change(User, :count)

      expect(response).to redirect_to(verification_path)
      expect(response.headers['Cache-Control']).to eq('no-store')
      expect(response.headers['Referrer-Policy']).to eq('no-referrer')

      follow_redirect!
      expect(response).to have_http_status(:ok)
      expect(response.headers['Cache-Control']).to eq('no-store')
      expect(response.headers['Referrer-Policy']).to eq('same-origin')
      expect(response.body).to include('victim@example.com')
      expect(response.body).not_to include('Your display name (optional)')

      expect(UserToken.find_usable(raw)).to be_present
      expect(al.reload.user_id).to be_nil
      expect(al.verified_at).to be_nil
      expect(session[:user_id]).to be_nil
    end

    it 'lets the email owner choose their own username and password even after an unsolicited registration request' do
      al = create(:alias, email: 'victim@example.com', user: nil)
      archive_person = al.person
      # Attacker initiates registration with victim email (cannot supply password or username)
      raw = start_registration('victim@example.com')

      open_verification_link(raw)
      post verification_path, params: {
        token: raw,
        username: 'victim_chosen',
        password: 'victim-password-123',
        password_confirmation: 'victim-password-123'
      }

      expect(response).to redirect_to(new_session_path)
      # Does not auto-sign in
      expect(session[:user_id]).to be_nil

      user = User.find_by(username: 'victim_chosen')
      expect(user).to be_present
      expect(user).to be_verified
      expect(user.person_id).to eq(archive_person.id)
      expect(al.reload.user_id).to eq(user.id)
      expect(al.verified_at).to be_present

      # Victim can sign in with their chosen password
      post session_path, params: { email: 'victim@example.com', password: 'victim-password-123' }
      expect(response).to redirect_to(root_path)
      expect(session[:user_id]).to eq(user.id)
    end

    it 'does not replace an existing signed-in session (prevents login CSRF)' do
      existing = create(:user, username: 'signedin', password: 'secret', password_confirmation: 'secret')
      existing_alias = create(:alias, user: existing, person: existing.person, email: 'signedin@example.com', verified_at: Time.current)
      existing.person.update!(default_alias_id: existing_alias.id)
      post session_path, params: { email: 'signedin@example.com', password: 'secret' }
      expect(session[:user_id]).to eq(existing.id)

      raw = start_registration('second@example.com')
      open_verification_link(raw)
      expect(response.body).to include('will not replace your current session')

      post verification_path, params: {
        token: raw,
        username: 'second_user',
        name: 'Second User',
        password: 'second-password-123',
        password_confirmation: 'second-password-123'
      }

      expect(response).to redirect_to(new_session_path)
      expect(session[:user_id]).to eq(existing.id)
    end
  end

  describe 'completing registration via POST /verify' do
    it 'creates user and alias for a new email and consumes sibling register and add_alias tokens' do
      other_user = create(:user, username: 'other')
      raw1 = start_registration('new@example.com')
      raw2 = start_registration('new@example.com')
      add_tok, = UserToken.issue!(purpose: 'add_alias', user: other_user, email: ' NEW@Example.com ', ttl: 1.hour)

      expect(UserToken.find_usable(raw1)).to be_present
      expect(UserToken.find_usable(raw2)).to be_present

      open_verification_link(raw1)
      expect(response.body).to include('Your display name (optional)')

      post verification_path, params: {
        token: raw1,
        username: 'newperson',
        name: 'New Person',
        password: 'secret123',
        password_confirmation: 'secret123'
      }

      expect(response).to redirect_to(new_session_path)
      expect(session[:user_id]).to be_nil

      user = User.find_by(username: 'newperson')
      expect(user).to be_verified
      al = user.aliases.sole
      expect(al.email).to eq('new@example.com')
      expect(al.name).to eq('New Person')
      expect(al.verified_at).to be_present
      expect(user.person.default_alias_id).to eq(al.id)

      expect(UserToken.find_usable(raw1)).to be_nil
      expect(UserToken.find_usable(raw2)).to be_nil
      expect(add_tok.reload).to be_consumed
    end

    it 'uses the submitted form token across tabs even if another token was opened later' do
      raw1 = start_registration('tab1@example.com')
      raw2 = start_registration('tab2@example.com')

      open_verification_link(raw1)
      # Second tab overwrites session[:pending_verification_token] with raw2
      open_verification_link(raw2)

      # First tab submits its form carrying raw1
      post verification_path, params: {
        token: raw1,
        username: 'tab1user',
        name: 'Tab One',
        password: 'secret123',
        password_confirmation: 'secret123'
      }

      expect(response).to redirect_to(new_session_path)
      expect(User.find_by(username: 'tab1user').aliases.first.email).to eq('tab1@example.com')
      expect(UserToken.find_usable(raw2)).to be_present
    end

    [
      [ 'password mismatch', { password_confirmation: 'other' }, /confirmation/i ],
      [ 'missing password confirmation', { password_confirmation: nil }, /confirmation/i ],
      [ 'non-string password confirmation', { password_confirmation: [ 'wrong' ] }, /confirmation/i ],
      [ 'short password', { password: 'short', password_confirmation: 'short' }, /too short/i ],
      [ 'reserved username', { username: 'global' }, /reserved/i ]
    ].each do |label, override, message|
      it "keeps the token usable and returns 422 on #{label}" do
        raw = start_registration('validfail@example.com')
        params = { token: raw, username: 'someone', password: 'secret123', password_confirmation: 'secret123' }.merge(override)
        params.delete(:password_confirmation) if override.key?(:password_confirmation) && override[:password_confirmation].nil?

        expect {
          post verification_path, params: params
        }.not_to change { [ User.count, Person.count, NameReservation.count ] }

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.headers['Cache-Control']).to eq('no-store')
        expect(response.headers['Referrer-Policy']).to eq('same-origin')
        expect(flash[:alert]).to match(message)
        expect(UserToken.find_usable(raw)).to be_present
      end
    end

    it 'keeps the token usable on RecordNotUnique username race and midway Alias failure and deadlock' do
      raw = start_registration('flaky@example.com')

      allow(Alias).to receive(:create!).and_raise(ActiveRecord::RecordInvalid.new(Alias.new))
      post verification_path, params: { token: raw, username: 'flaky', password: 'secret123', password_confirmation: 'secret123' }
      expect(response).to have_http_status(:unprocessable_content)
      expect(User.find_by(username: 'flaky')).to be_nil
      expect(UserToken.find_usable(raw)).to be_present

      allow(Alias).to receive(:create!).and_call_original
      allow_any_instance_of(User).to receive(:save!).and_raise(ActiveRecord::RecordNotUnique.new('dup'))
      post verification_path, params: { token: raw, username: 'flaky', password: 'secret123', password_confirmation: 'secret123' }
      expect(response).to have_http_status(:unprocessable_content)
      expect(flash[:alert]).to match(/already taken/i)
      expect(UserToken.find_usable(raw)).to be_present

      allow_any_instance_of(User).to receive(:save!).and_raise(ActiveRecord::Deadlocked.new('deadlock'))
      post verification_path, params: { token: raw, username: 'flaky', password: 'secret123', password_confirmation: 'secret123' }
      expect(response).to have_http_status(:unprocessable_content)
      expect(flash[:alert]).to match(/try again/i)
      expect(UserToken.find_usable(raw)).to be_present

      allow_any_instance_of(User).to receive(:save!).and_call_original
      post verification_path, params: { token: raw, username: 'flaky', password: 'secret123', password_confirmation: 'secret123' }
      expect(response).to redirect_to(new_session_path)
      expect(User.find_by(username: 'flaky')).to be_verified
    end

    it 'refuses GET and POST /verify without consuming the token when email becomes claimed meanwhile' do
      raw = start_registration('claimed@example.com')
      owner = create(:user, username: 'owner')
      create(:alias, email: 'claimed@example.com', person: owner.person, user: nil)

      get verification_path(token: raw)
      follow_redirect!
      expect(response).to redirect_to(new_session_path)
      expect(flash[:alert]).to eq('This email is already claimed. Please sign in.')
      expect(UserToken.find_usable(raw)).to be_present
      expect(session[:pending_verification_token]).to be_nil

      post verification_path, params: { token: raw, username: 'late', password: 'secret123', password_confirmation: 'secret123' }
      expect(response).to redirect_to(new_session_path)
      expect(flash[:alert]).to eq('This email is already claimed. Please sign in.')
      expect(User.find_by(username: 'late')).to be_nil
      expect(UserToken.find_usable(raw)).to be_present
    end

    it 'handles missing, malformed, expired, and already-consumed tokens cleanly and clears stale session state' do
      valid_raw = start_registration('keep@example.com')
      get verification_path(token: valid_raw)
      expect(session[:pending_verification_token]).to eq(valid_raw)

      # Invalid query token clears stale session token instead of falling back to it
      get verification_path(token: 'not-a-valid-token')
      expect(response).to redirect_to(root_path)
      expect(flash[:alert]).to eq(VerificationsController::INVALID_LINK_ALERT)
      expect(session[:pending_verification_token]).to be_nil

      # Malformed non-string token param
      get '/verify?token[]=bad'
      expect(response).to redirect_to(root_path)
      expect(flash[:alert]).to eq(VerificationsController::INVALID_LINK_ALERT)

      post verification_path, params: { token: [ 'bad' ] }
      expect(response).to redirect_to(root_path)
      expect(flash[:alert]).to eq(VerificationsController::INVALID_LINK_ALERT)

      # Missing token on GET /verify without session
      get verification_path
      expect(response).to redirect_to(root_path)
      expect(flash[:alert]).to eq(VerificationsController::INVALID_LINK_ALERT)

      # Expired while form open
      open_verification_link(valid_raw)
      travel 25.hours do
        post verification_path, params: { token: valid_raw, username: 'late', password: 'secret123', password_confirmation: 'secret123' }
        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to eq(VerificationsController::INVALID_LINK_ALERT)
        expect(User.find_by(username: 'late')).to be_nil
      end

      # Double submit
      raw_twice = start_registration('twice@example.com')
      post verification_path, params: { token: raw_twice, username: 'twice', password: 'secret123', password_confirmation: 'secret123' }
      expect(response).to redirect_to(new_session_path)
      post verification_path, params: { token: raw_twice, username: 'twice2', password: 'secret123', password_confirmation: 'secret123' }
      expect(response).to redirect_to(root_path)
      expect(flash[:alert]).to eq(VerificationsController::INVALID_LINK_ALERT)
    end

    it 'redirects reset_password tokens to clean edit_password_path via session without changing state' do
      user = create(:user, password: 'secret123', password_confirmation: 'secret123')
      create(:alias, user: user, person: user.person, email: 'reset@example.com', verified_at: Time.current)
      token, raw = UserToken.issue!(purpose: 'reset_password', user: user, email: 'reset@example.com', ttl: 30.minutes)

      get verification_path(token: raw)
      expect(response).to redirect_to(edit_password_path)
      expect(session[ApplicationController::PENDING_PASSWORD_RESET_TOKEN_KEY]).to eq(raw)
      expect(token.reload).not_to be_consumed
    end
  end

  describe 'pre-change registration links (user_id set)' do
    it 'refuses pre-change register links on GET and POST without consuming, and releases the old username on new registration' do
      old_person = Person.create!
      old_user = User.create!(
        person: old_person,
        username: 'myname',
        password: 'attacker-password',
        password_confirmation: 'attacker-password',
        verified_at: nil
      )
      old_token, old_raw = UserToken.issue!(
        purpose: 'register',
        user: old_user,
        email: 'legacy@example.com',
        ttl: User::UNVERIFIED_TTL
      )

      get verification_path(token: old_raw)
      expect(response).to redirect_to(new_registration_path)
      expect(flash[:alert]).to eq(VerificationsController::LEGACY_REGISTER_ALERT)
      expect(old_token.reload).not_to be_consumed
      expect(old_user.reload).not_to be_verified

      post verification_path, params: {
        token: old_raw,
        username: 'myname',
        password: 'new-password-123',
        password_confirmation: 'new-password-123'
      }
      expect(response).to redirect_to(new_registration_path)
      expect(flash[:alert]).to eq(VerificationsController::LEGACY_REGISTER_ALERT)
      expect(old_token.reload).not_to be_consumed
      expect(old_user.reload).not_to be_verified

      # Registering again with the same email and picking the same username succeeds
      new_raw = start_registration('legacy@example.com')

      # If validation fails first, rollback restores the pre-change user cleanly
      post verification_path, params: {
        token: new_raw,
        username: 'myname',
        password: 'new-password-123',
        password_confirmation: 'mismatch'
      }
      expect(response).to have_http_status(:unprocessable_content)
      expect(User.exists?(old_user.id)).to be true

      # Valid submission deletes the dead pre-change unverified user and succeeds with 'myname'
      post verification_path, params: {
        token: new_raw,
        username: 'myname',
        name: 'Real Owner',
        password: 'new-password-123',
        password_confirmation: 'new-password-123'
      }
      expect(response).to redirect_to(new_session_path)
      expect(User.exists?(old_user.id)).to be false
      expect(Person.exists?(old_person.id)).to be false

      created = User.find_by(username: 'myname')
      expect(created).to be_present
      expect(created).to be_verified
      expect(created.authenticate('new-password-123')).to eq(created)
      expect(created.authenticate('attacker-password')).to be false
    end
  end

  describe 'password login' do
    it 'signs in with verified alias and password' do
      user = create(:user, password: 'secret', password_confirmation: 'secret')
      al = create(:alias, user: user, email: 'login@example.com')
      user.person.update!(default_alias_id: al.id) if user.person.default_alias_id.nil?
      Alias.by_email('login@example.com').update_all(verified_at: Time.current)

      post session_path, params: { email: 'login@example.com', password: 'secret' }
      expect(response).to redirect_to(root_path)
    end
  end

  describe 'CSRF protection and non-controller /verify security headers' do
    around do |example|
      prev = ActionController::Base.allow_forgery_protection
      ActionController::Base.allow_forgery_protection = true
      example.run
    ensure
      ActionController::Base.allow_forgery_protection = prev
    end

    it 'rejects POST /verify and DELETE /verify without a valid authenticity token and sets no-store/same-origin' do
      token, raw = UserToken.issue!(purpose: 'register', email: 'csrf-verify@example.com', ttl: 24.hours)

      post verification_path, params: { token: raw, username: 'csrfuser', password: 'secret123', password_confirmation: 'secret123' }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.headers['Cache-Control']).to eq('no-store')
      expect(response.headers['Referrer-Policy']).to eq('same-origin')
      expect(token.reload).not_to be_consumed
      expect(User.find_by(username: 'csrfuser')).to be_nil

      delete verification_path
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.headers['Cache-Control']).to eq('no-store')
      expect(response.headers['Referrer-Policy']).to eq('same-origin')
    end

    it 'sets no-store and no-referrer on allow_browser 406 responses for /verify' do
      get verification_path(token: 'secret123'), headers: {
        'User-Agent' => 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/90.0.4430.93 Safari/537.36'
      }
      expect(response).to have_http_status(:not_acceptable)
      expect(response.headers['Cache-Control']).to eq('no-store')
      expect(response.headers['Referrer-Policy']).to eq('no-referrer')
    end

    it 'keeps no-referrer for any query string, also with a pending token' do
      _, raw = UserToken.issue!(purpose: 'register', email: 'query@example.com', ttl: 24.hours)
      get verification_path(token: raw)

      get verification_path(x: 1)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include('query@example.com')
      expect(response.headers['Referrer-Policy']).to eq('no-referrer')
    end

    it 'sets the same headers for /verify.html' do
      _, raw = UserToken.issue!(purpose: 'register', email: 'path@example.com', ttl: 24.hours)

      get '/verify.html', params: { token: raw }
      expect(response).to redirect_to(verification_path)
      expect(response.headers['Cache-Control']).to eq('no-store')
      expect(response.headers['Referrer-Policy']).to eq('no-referrer')

      get '/verify.html'
      expect(response).to have_http_status(:ok)
      expect(response.headers['Cache-Control']).to eq('no-store')
      expect(response.headers['Referrer-Policy']).to eq('same-origin')
    end

    describe 'forms of /verify' do
      def form_token
        response.parsed_body.at_css(".session-form input[name='authenticity_token']")['value']
      end

      def submit_verification(raw, origin:, **params)
        post verification_path,
             params: { token: raw, authenticity_token: form_token, **params },
             headers: { 'Origin' => origin }
      end

      it 'completes a registration with the origin of the site, refuses a null origin' do
        token, raw = UserToken.issue!(purpose: 'register', email: 'origin@example.com', ttl: 24.hours)
        account = { username: 'originuser', password: 'secret123', password_confirmation: 'secret123' }
        get verification_path(token: raw)
        follow_redirect!

        submit_verification(raw, origin: 'null', **account)
        expect(response).to have_http_status(:unprocessable_content)
        expect(token.reload).not_to be_consumed
        expect(User.find_by(username: 'originuser')).to be_nil

        get verification_path
        submit_verification(raw, origin: 'http://www.example.com', **account, password_confirmation: 'other')
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.headers['Referrer-Policy']).to eq('same-origin')

        submit_verification(raw, origin: 'http://www.example.com', **account)
        expect(response).to redirect_to(new_session_path)
        expect(User.find_by(username: 'originuser')).to be_verified
      end

      it 'adds an address with the origin of the site, refuses a null origin' do
        user = create(:user, password: 'secret', password_confirmation: 'secret')
        create(:alias, user: user, email: 'origin-owner@example.com', verified_at: Time.current)
        token, raw = UserToken.issue!(purpose: 'add_alias', user: user, email: 'origin-new@example.com',
                                      ttl: 1.hour, metadata: { name: 'Origin New' }.to_json)
        get new_session_path
        post session_path, params: { email: 'origin-owner@example.com', password: 'secret',
                                     authenticity_token: form_token }
        get verification_path(token: raw)
        follow_redirect!

        submit_verification(raw, origin: 'null')
        expect(response).to have_http_status(:unprocessable_content)
        expect(token.reload).not_to be_consumed
        expect(Alias.by_email('origin-new@example.com')).not_to exist

        get verification_path
        submit_verification(raw, origin: 'http://www.example.com')
        expect(response).to redirect_to(settings_account_path)
        expect(Alias.by_email('origin-new@example.com').where(user: user)).to exist
      end
    end
  end
end
