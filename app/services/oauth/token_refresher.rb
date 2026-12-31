require "json"

module OAuth
  # Asks Google for a new access token. The user can revoke or authorize again
  # meanwhile, so the answer counts only for the refresh token that was sent.
  class TokenRefresher
    TOKEN_URL = "https://oauth2.googleapis.com/token"
    NETWORK_ERRORS = [ SocketError, SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError,
                       Net::ProtocolError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError ].freeze

    def self.call(identity)
      sent = identity.refresh_token
      response = request(sent)
      status = response.code.to_i
      body = parse(response.body)

      if status == 200 && body["access_token"].present?
        if_unchanged(identity, sent) do
          identity.update!(
            access_token:            body["access_token"],
            access_token_expires_at: body["expires_in"].to_i.seconds.from_now
          )
        end
      elsif status == 200 || status == 429 || status >= 500
        raise Gmail::TransientError, "token request: #{status} #{body['error']}"
      elsif body["error"] == "invalid_grant"
        dropped = if_unchanged(identity, sent) { identity.drop_grant! }
        raise Gmail::AuthRevokedError, response.body if dropped
      else
        raise Gmail::TokenRefusedError, "token request: #{status} #{response.body}"
      end
    end

    def self.fresh?(identity)
      identity.access_token.present? &&
        identity.access_token_expires_at &&
        identity.access_token_expires_at > 1.minute.from_now
    end

    def self.request(refresh_token)
      GoogleHttp.post_form(TOKEN_URL, {
        client_id:     ENV.fetch("GOOGLE_CLIENT_ID"),
        client_secret: ENV.fetch("GOOGLE_CLIENT_SECRET"),
        refresh_token: refresh_token,
        grant_type:    "refresh_token"
      })
    rescue *NETWORK_ERRORS => e
      raise Gmail::TransientError, "token request: #{e.class}: #{e.message}"
    end
    private_class_method :request

    def self.parse(text)
      body = JSON.parse(text.to_s)
      body.is_a?(Hash) ? body : {}
    rescue JSON::ParserError
      {}
    end
    private_class_method :parse

    # compared in Ruby, the same token is encrypted differently each time
    def self.if_unchanged(identity, sent)
      identity.with_lock do
        next false unless identity.refresh_token == sent
        yield
        true
      end
    rescue ActiveRecord::RecordNotFound
      false
    end
    private_class_method :if_unchanged
  end
end
