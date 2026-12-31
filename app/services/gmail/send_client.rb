require "net/http"
require "json"
require "base64"
require "zlib"

module Gmail
  class SendClient
    URL = "https://gmail.googleapis.com/gmail/v1/users/me/messages/send"

    def self.send_raw(identity, rfc822_string)
      uri = URI(URL)
      raw = Base64.urlsafe_encode64(rfc822_string)

      req = Net::HTTP::Post.new(uri)
      req["Authorization"] = "Bearer #{identity.access_token}"
      req["Content-Type"]  = "application/json"
      req.body = { raw: raw }.to_json

      submitting = false
      res =
        begin
          Net::HTTP.start(uri.host, uri.port, use_ssl: true) do |http|
            submitting = true
            http.request(req)
          end
        rescue Timeout::Error, SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError,
               Net::ProtocolError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error => e
          error = submitting ? UncertainError : TransientError
          raise error, "network error: #{e.class}: #{e.message}"
        end

      case res.code.to_i
      when 200      then JSON.parse(res.body.to_s)
      when 401      then raise UnauthorizedError, res.body
      when 403      then raise ScopeError,       res.body
      when 429      then raise TransientError,   res.body
      when 400..499 then raise PermanentError,   res.body
      else               raise UncertainError, "unexpected Gmail send status #{res.code}"
      end
    rescue JSON::ParserError
      raise UncertainError, "invalid Gmail send response"
    end
  end
end
