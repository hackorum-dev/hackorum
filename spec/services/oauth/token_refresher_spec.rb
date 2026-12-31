require 'rails_helper'

RSpec.describe OAuth::TokenRefresher do
  before do
    ENV['GOOGLE_CLIENT_ID']     ||= 'test-client-id'
    ENV['GOOGLE_CLIENT_SECRET'] ||= 'test-client-secret'
  end

  let(:identity) {
    create(:identity, refresh_token: 'r1', access_token: nil, access_token_expires_at: nil)
  }

  # the block runs while google "answers"
  def google_answers(code, body, &meanwhile)
    body = body.to_json unless body.is_a?(String)
    allow(OAuth::GoogleHttp).to receive(:post_form) do |_url, _params|
      meanwhile&.call
      double('Net::HTTPResponse', body: body, code: code.to_s)
    end
  end

  def stored
    Identity.find(identity.id)
  end

  it 'knows a fresh access token' do
    expect(described_class.fresh?(identity)).to be_falsey
    identity.update!(access_token: 'a', access_token_expires_at: 5.minutes.from_now)
    expect(described_class.fresh?(identity)).to be(true)
    identity.update!(access_token_expires_at: 30.seconds.from_now)
    expect(described_class.fresh?(identity)).to be(false)
  end

  it 'stores a new access token' do
    google_answers(200, { access_token: 'newA', expires_in: 3600 })
    described_class.call(identity)
    expect(stored.access_token).to eq('newA')
    expect(stored.access_token_expires_at).to be_within(2.seconds).of(1.hour.from_now)
    expect(OAuth::GoogleHttp).to have_received(:post_form)
      .with(described_class::TOKEN_URL, hash_including(refresh_token: 'r1', grant_type: 'refresh_token'))
  end

  it 'deletes the grant on invalid_grant' do
    google_answers(400, { error: 'invalid_grant' })
    expect { described_class.call(identity) }.to raise_error(Gmail::AuthRevokedError)
    expect(stored).to have_attributes(refresh_token: nil, access_token: nil)
    expect(stored.send_revoked_at).not_to be_nil
  end

  [ [ 401, { error: 'invalid_client' } ], [ 400, { error: 'invalid_request' } ], [ 403, 'no json' ], [ 400, [ 'invalid_grant' ] ] ].each do |code, body|
    it "keeps the grant on #{code} #{body}" do
      google_answers(code, body)
      expect { described_class.call(identity) }.to raise_error(Gmail::TokenRefusedError)
      expect(stored).to have_attributes(refresh_token: 'r1', send_revoked_at: nil)
    end
  end

  [ 429, 500, 503 ].each do |code|
    it "raises TransientError on #{code}, whatever the body says" do
      google_answers(code, { error: 'invalid_grant' })
      expect { described_class.call(identity) }.to raise_error(Gmail::TransientError)
      expect(stored).to have_attributes(refresh_token: 'r1', send_revoked_at: nil)
    end
  end

  [ Net::OpenTimeout, Net::ReadTimeout, SocketError, Errno::ECONNREFUSED, Errno::ECONNRESET, EOFError, OpenSSL::SSL::SSLError,
    Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError ].each do |error|
    it "raises TransientError on #{error}" do
      allow(OAuth::GoogleHttp).to receive(:post_form).and_raise(error)
      expect { described_class.call(identity) }.to raise_error(Gmail::TransientError)
      expect(stored.refresh_token).to eq('r1')
    end
  end

  it 'raises TransientError when a 200 has no access_token' do
    google_answers(200, { expires_in: 3600 })
    expect { described_class.call(identity) }.to raise_error(Gmail::TransientError)
    expect(stored.access_token).to be_nil
  end

  it 'ignores a late invalid_grant after the user authorized again' do
    google_answers(400, { error: 'invalid_grant' }) { stored.update!(refresh_token: 'r2', access_token: 'a2') }
    described_class.call(identity)
    expect(stored).to have_attributes(refresh_token: 'r2', access_token: 'a2', send_revoked_at: nil)
  end

  it 'ignores a late access token after the user revoked' do
    google_answers(200, { access_token: 'late', expires_in: 3600 }) { stored.drop_grant! }
    described_class.call(identity)
    expect(stored).to have_attributes(refresh_token: nil, access_token: nil)
  end

  it 'ignores a late access token after the user authorized again' do
    google_answers(200, { access_token: 'late', expires_in: 3600 }) { stored.update!(refresh_token: 'r2', access_token: 'a2') }
    described_class.call(identity)
    expect(stored).to have_attributes(refresh_token: 'r2', access_token: 'a2')
  end

  it 'ignores an answer for a login that is gone' do
    google_answers(200, { access_token: 'late', expires_in: 3600 }) { stored.destroy! }
    expect { described_class.call(identity) }.not_to raise_error
  end
end
