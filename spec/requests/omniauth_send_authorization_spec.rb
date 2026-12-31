require 'rails_helper'

RSpec.describe 'Send authorization callback', type: :request do
  let(:user) { create(:user) }
  let!(:enrollment) { create(:user_feature, user: user, feature: "email_sending") }

  before do
    OmniAuth.config.test_mode = true
    sign_in_as(user)

    OmniAuth.config.mock_auth[:google_oauth2] = OmniAuth::AuthHash.new(
      provider: 'google_oauth2',
      uid: 'g-uid-1',
      info:    { email: 'alice@gmail.com', name: 'Alice' },
      credentials: {
        token: 'a-tok',
        refresh_token: 'r-tok',
        scope: "openid email #{OAuth::Scopes::GMAIL_SEND}",
        expires_at: 1.hour.from_now.to_i
      }
    )
    Rails.application.env_config['omniauth.auth'] =
      OmniAuth.config.mock_auth[:google_oauth2]
    Rails.application.env_config['omniauth.params'] = { 'send' => '1' }
  end

  def trigger_callback
    post '/auth/google_oauth2?send=1'
    follow_redirect!
  end

  it 'persists tokens and scope on identity, verifies the alias and redirects to settings', :aggregate_failures do
    trigger_callback
    expect(response).to redirect_to(settings_account_path)
    identity = user.reload.identities.find_by(uid: 'g-uid-1')
    expect(identity).to be_present
    expect(identity.refresh_token).to eq('r-tok')
    expect(identity.access_token).to eq('a-tok')
    expect(identity.access_token_expires_at).to be_within(2.seconds).of(1.hour.from_now)
    expect(identity.send_authorized_at).not_to be_nil
    expect(identity.send_revoked_at).to be_nil
    expect(identity.scopes).to eq("openid email #{OAuth::Scopes::GMAIL_SEND}")
    al = user.aliases.find_by(email: 'alice@gmail.com')
    expect(al).to be_present
    expect(al.verified_at).not_to be_nil
    follow_redirect!
    expect(flash[:notice]).to be_present
  end

  it 'rejects when not signed in' do
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(nil)
    allow_any_instance_of(ApplicationController).to receive(:user_signed_in?).and_return(false)
    trigger_callback
    expect(response).to redirect_to(new_session_path)
  end

  it "rejects users without the email_sending feature" do
    unenrolled = create(:user)
    sign_in_as(unenrolled)
    trigger_callback
    expect(response).to redirect_to(settings_account_path)
    expect(unenrolled.reload.identities).to be_empty
  end

  it "allows admin users without explicit enrollment" do
    admin = create(:user, admin: true)
    sign_in_as(admin)
    trigger_callback
    expect(admin.reload.identities.find_by(uid: "g-uid-1")).to be_present
  end

  describe 'an incomplete answer' do
    let!(:before) {
      create(:identity, user: user, uid: 'g-uid-1', email: 'alice@gmail.com', refresh_token: 'old', access_token: 'old-a',
                        scopes: 'old scopes', send_authorized_at: 1.day.ago)
    }
    let!(:archive) { create(:alias, email: 'alice@gmail.com', name: 'Archive Alice') }
    let!(:open_link) { UserToken.issue!(purpose: 'register', email: 'alice@gmail.com', ttl: 24.hours).first }

    def credentials = OmniAuth.config.mock_auth[:google_oauth2].credentials

    [
      [ 'without a refresh token', -> { credentials.delete('refresh_token') } ],
      [ 'without scopes', -> { credentials.delete('scope') } ],
      [ 'without the permission to send', -> { credentials.scope = 'openid email profile' } ],
      [ 'with a scope that only looks like it', -> { credentials.scope = "openid #{OAuth::Scopes::GMAIL_SEND}.settings" } ]
    ].each do |name, change|
      it "changes nothing #{name}", :aggregate_failures do
        instance_exec(&change)

        expect { trigger_callback }.not_to change { [ Person.count, Alias.count, Identity.count ] }

        expect(response).to redirect_to(settings_account_path)
        expect(flash[:alert]).to include('did not give the permission to send')
        expect(before.reload).to have_attributes(refresh_token: 'old', access_token: 'old-a', scopes: 'old scopes', send_revoked_at: nil)
        expect(archive.reload).to have_attributes(user_id: nil, verified_at: nil)
        expect(open_link.reload).not_to be_consumed
      end
    end
  end

  it 'replaces tokens that can not be decrypted' do
    identity = create(:identity, user: user, uid: 'g-uid-1', email: 'alice@gmail.com', refresh_token: 'old')
    Identity.connection.execute("UPDATE identities SET refresh_token = 'broken', access_token = 'broken'")

    trigger_callback

    expect(flash[:notice]).to eq('Sending authorized.')
    expect(identity.reload).to have_attributes(refresh_token: 'r-tok', access_token: 'a-tok', send_revoked_at: nil)
  end

  it 'keeps an authorization of another login' do
    other = create(:identity, user: user, uid: 'g-uid-2', refresh_token: 'other', send_authorized_at: 1.day.ago)
    trigger_callback
    expect(user.identities.send_authorized.count).to eq(2)
    expect(other.reload.refresh_token).to eq('other')
  end

  it 'consumes pending register and add_alias tokens for the normalized email' do
    other = create(:user)
    reg_tok, = UserToken.issue!(purpose: 'register', email: ' Alice@Gmail.com ', ttl: 24.hours)
    add_tok, = UserToken.issue!(purpose: 'add_alias', user: other, email: 'ALICE@gmail.com', ttl: 1.hour)

    trigger_callback
    expect(response).to redirect_to(settings_account_path)
    expect(reg_tok.reload).to be_consumed
    expect(add_tok.reload).to be_consumed
  end
end
