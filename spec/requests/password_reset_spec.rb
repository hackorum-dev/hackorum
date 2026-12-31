require 'rails_helper'

RSpec.describe 'Password reset', type: :request do
  include ActiveJob::TestHelper

  before { clear_enqueued_jobs && ActionMailer::Base.deliveries.clear }

  it 'resets password via emailed token' do
    user = create(:user, password: 'oldsecret', password_confirmation: 'oldsecret')
    al = create(:alias, user: user, email: 'reset@example.com')
    user.person.update!(default_alias_id: al.id) if user.person.default_alias_id.nil?
    Alias.by_email('reset@example.com').update_all(verified_at: Time.current)

    perform_enqueued_jobs do
      post password_path, params: { email: 'reset@example.com' }
      expect(response).to redirect_to(new_session_path)
    end

    raw = extract_raw_token_from_mailer
    get edit_password_path(token: raw)
    expect(response).to have_http_status(:ok)

    patch password_path, params: { token: raw, password: 'newsecret', password_confirmation: 'newsecret' }
    expect(response).to redirect_to(new_session_path)

    post session_path, params: { email: 'reset@example.com', password: 'newsecret' }
    expect(response).to redirect_to(root_path)
  end

  it 'keeps the token usable after a failed update' do
    user = create(:user, password: 'oldsecret', password_confirmation: 'oldsecret')
    create(:alias, user: user, person: user.person, email: 'x@example.com', verified_at: Time.current)
    _, raw = UserToken.issue!(purpose: 'reset_password', user: user, email: 'x@example.com', ttl: 30.minutes)

    patch password_path, params: { token: raw, password: 'newsecret', password_confirmation: 'typo' }
    expect(response).to have_http_status(:unprocessable_content)
    expect(user.reload.authenticate('oldsecret')).to be_truthy
    expect(UserToken.find_usable(raw)).to be_present

    patch password_path, params: { token: raw, password: 'newsecret', password_confirmation: 'newsecret' }
    expect(response).to redirect_to(new_session_path)
    expect(user.reload.authenticate('newsecret')).to be_truthy

    patch password_path, params: { token: raw, password: 'other', password_confirmation: 'other' }
    expect(response).to redirect_to(new_password_path)
    expect(user.reload.authenticate('newsecret')).to be_truthy
  end

  it 'refuses a new password equal to the mail password' do
    user = create(:user, password: 'oldsecret', password_confirmation: 'oldsecret')
    Mailbox.grant!(user: user, login: 'resetter').change_password('mail secret one')
    create(:alias, user: user, person: user.person, email: 'x@example.com', verified_at: Time.current)
    _, raw = UserToken.issue!(purpose: 'reset_password', user: user, email: 'x@example.com', ttl: 30.minutes)

    patch password_path, params: { token: raw, password: 'mail secret one', password_confirmation: 'mail secret one' }
    expect(response).to have_http_status(:unprocessable_content)
    expect(user.reload.authenticate('oldsecret')).to be_truthy
  end

  it 'invalidates other reset tokens once one is used' do
    user = create(:user, password: 'oldsecret', password_confirmation: 'oldsecret')
    create(:alias, user: user, person: user.person, email: 'x@example.com', verified_at: Time.current)
    _, first = UserToken.issue!(purpose: 'reset_password', user: user, email: 'x@example.com', ttl: 30.minutes)
    _, second = UserToken.issue!(purpose: 'reset_password', user: user, email: 'x@example.com', ttl: 30.minutes)

    patch password_path, params: { token: first, password: 'newsecret', password_confirmation: 'newsecret' }
    expect(response).to redirect_to(new_session_path)
    expect(UserToken.find_usable(second, purpose: 'reset_password')).to be_nil
  end

  describe 'the links of an address' do
    let(:user) { create(:user, password: 'oldsecret', password_confirmation: 'oldsecret') }
    let!(:address) { create(:alias, user: user, person: user.person, email: 'me@example.com', verified_at: Time.current) }
    let(:tokens) { UserToken.where(purpose: 'reset_password').order(:id) }

    def ask(email = 'me@example.com')
      post password_path, params: { email: email }
      [ response.status, response.location, flash[:notice], flash[:alert] ]
    end

    it 'sends at most 5 that still work, with the same answer', :aggregate_failures do
      unknown = ask('nobody@example.com')
      answers = Array.new(7) { ask(' Me@example.com') }
      expect(answers.uniq).to eq([ unknown ])
      expect(ActionMailer::Base.deliveries.size).to eq(5)

      other = create(:alias, user: user, person: user.person, email: 'work@example.com', verified_at: Time.current)
      ask(other.email)
      expect(ActionMailer::Base.deliveries.size).to eq(6)

      travel(31.minutes) { ask }
      expect(ActionMailer::Base.deliveries.size).to eq(7)
    end

    it 'counts again after a reset' do
      5.times { ask }
      patch password_path, params: { token: extract_raw_token_from_mailer, password: 'newsecret', password_confirmation: 'newsecret' }
      expect(response).to redirect_to(new_session_path)
      expect { ask }.to change { ActionMailer::Base.deliveries.size }.by(1)
    end

    it 'deletes the link when the mail fails, with the same answer' do
      fine = ask
      allow_any_instance_of(Mail::Message).to receive(:deliver).and_raise(Net::SMTPServerBusy, 'me@example.com')
      allow(Rails.logger).to receive(:error)
      expect(ask).to eq(fine)
      expect(tokens.count).to eq(1)
      expect(Rails.logger).to have_received(:error).with('Password reset mail failed: Net::SMTPServerBusy')
    end

    it 'holds no lock while it sends the mail' do
      depth = User.connection.open_transactions
      expect_any_instance_of(Mail::Message).to receive(:deliver) { expect(User.connection.open_transactions).to eq(depth) }
      ask
    end

    it 'needs a verified address of an active account, also later', :aggregate_failures do
      ask
      raw = extract_raw_token_from_mailer
      address.update_columns(verified_at: nil)
      get edit_password_path(token: raw)
      expect(response).to redirect_to(new_password_path)
      patch password_path, params: { token: raw, password: 'newsecret', password_confirmation: 'newsecret' }
      expect(response).to redirect_to(new_password_path)
      expect(user.reload.authenticate('oldsecret')).to be_truthy
      expect { ask }.not_to change(tokens, :count)

      address.update_columns(verified_at: Time.current)
      user.update_columns(deleted_at: Time.current)
      expect { ask }.not_to change(tokens, :count)
    end

    it 'accepts 20 requests in an hour from an IP address, for all addresses' do
      counts = Hash.new(0)
      allow(PasswordsController.cache_store).to receive(:increment) do |key, by, **|
        counts[key] += by if key.start_with?('rate-limit')
      end
      20.times { |i| expect(ask("nobody#{i}@example.com")[1]).to end_with('/session/new') }
      expect(ask[3]).to eq('Too many requests. Try again later.')
      expect(ask('nobody@example.com')).to eq(ask)
      expect(ActionMailer::Base.deliveries).to be_empty
    end
  end

  it 'rejects edit with an invalid token' do
    get edit_password_path(token: 'bogus')
    expect(response).to redirect_to(new_password_path)
  end

  def extract_raw_token_from_mailer
    mail = ActionMailer::Base.deliveries.last
    expect(mail).to be_present
    url = mail.body.encoded[%r{https?://[^\s]+}]
    Rack::Utils.parse_query(URI.parse(url).query)['token']
  end
end
