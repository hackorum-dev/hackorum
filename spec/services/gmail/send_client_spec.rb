require 'rails_helper'

RSpec.describe Gmail::SendClient do
  let(:identity) { create(:identity, access_token: 'tok') }
  let(:rfc822)   { "From: x@y\r\n\r\nbody" }

  def stub_response(code:, body: '')
    res = double('Net::HTTPResponse', code: code.to_s, body: body)
    http = double('Net::HTTP')
    allow(http).to receive(:request).and_return(res)
    allow(Net::HTTP).to receive(:start).and_yield(http)
    res
  end

  it 'raises UnauthorizedError on 401' do
    stub_response(code: 401, body: 'unauthorized')
    expect { described_class.send_raw(identity, rfc822) }
      .to raise_error(Gmail::UnauthorizedError)
  end

  it 'raises ScopeError on 403 (insufficient scope, not auth revocation)' do
    stub_response(code: 403, body: 'Request had insufficient authentication scopes.')
    expect { described_class.send_raw(identity, rfc822) }
      .to raise_error(Gmail::ScopeError)
  end

  it 'raises PermanentError on other 4xx' do
    stub_response(code: 400, body: 'bad')
    expect { described_class.send_raw(identity, rfc822) }
      .to raise_error(Gmail::PermanentError)
  end

  it 'raises UncertainError on 5xx' do
    stub_response(code: 503, body: 'down')
    expect { described_class.send_raw(identity, rfc822) }
      .to raise_error(Gmail::UncertainError)
  end

  it 'raises TransientError on 429' do
    stub_response(code: 429, body: 'slow down')
    expect { described_class.send_raw(identity, rfc822) }
      .to raise_error(Gmail::TransientError)
  end

  it 'maps Net::ReadTimeout to UncertainError' do
    http = double('Net::HTTP')
    allow(http).to receive(:request).and_raise(Net::ReadTimeout.new('timeout'))
    allow(Net::HTTP).to receive(:start).and_yield(http)
    expect { described_class.send_raw(identity, rfc822) }
      .to raise_error(Gmail::UncertainError, /network error: Net::ReadTimeout/)
  end

  [ OpenSSL::SSL::SSLError, Errno::ECONNRESET, EOFError, Errno::ECONNREFUSED ].each do |error|
    it "retries #{error} while connecting" do
      allow(Net::HTTP).to receive(:start).and_raise(error)
      expect { described_class.send_raw(identity, rfc822) }.to raise_error(Gmail::TransientError)
    end
  end

  [ OpenSSL::SSL::SSLError, Net::HTTPBadResponse, Errno::EPIPE, Errno::ECONNRESET,
    Net::ProtocolError, Timeout::Error, Net::WriteTimeout, Errno::ETIMEDOUT, Errno::ECONNREFUSED ].each do |error|
    it "does not retry #{error} during the request" do
      http = double('Net::HTTP')
      allow(http).to receive(:request).and_raise(error)
      allow(Net::HTTP).to receive(:start).and_yield(http)
      expect { described_class.send_raw(identity, rfc822) }.to raise_error(Gmail::UncertainError)
    end
  end

  it 'treats a broken success response as uncertain' do
    stub_response(code: 200, body: '{')
    expect { described_class.send_raw(identity, rfc822) }.to raise_error(Gmail::UncertainError)
  end

  it 'maps Net::OpenTimeout to TransientError' do
    allow(Net::HTTP).to receive(:start).and_raise(Net::OpenTimeout.new('connect'))
    expect { described_class.send_raw(identity, rfc822) }
      .to raise_error(Gmail::TransientError, /Net::OpenTimeout/)
  end

  it 'sends base64url-encoded raw, Bearer auth header, JSON content type, and returns the parsed JSON' do
    captured = nil
    res = double('Net::HTTPResponse', code: '200', body: '{"id":"abc"}')
    http = double('Net::HTTP')
    allow(http).to receive(:request) { |req| captured = req; res }
    allow(Net::HTTP).to receive(:start).and_yield(http)
    expect(described_class.send_raw(identity, rfc822)).to eq({ "id" => "abc" })
    expect(captured["Authorization"]).to eq('Bearer tok')
    expect(captured["Content-Type"]).to eq('application/json')
    body = JSON.parse(captured.body)
    expect(Base64.urlsafe_decode64(body['raw'])).to eq(rfc822)
  end
end
