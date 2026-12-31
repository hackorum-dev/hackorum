# frozen_string_literal: true

class VerificationSecurityHeaders
  VERIFY_PATH = %r{\A/verify(?:\.[^/]+)?/?\z}
  PASSWORD_EDIT_PATH = %r{\A/password/edit(?:\.[^/]+)?/?\z}
  PASSWORD_PATH = %r{\A/password(?:\.[^/]+)?/?\z}
  PASSWORD_UPDATE_METHODS = %w[PATCH PUT].freeze

  # no-referrer keeps a token in the URL private, but browsers send Origin: null with forms then
  def self.referrer_policy(query_string)
    query_string.to_s.empty? ? "same-origin" : "no-referrer"
  end

  def initialize(app)
    @app = app
  end

  def call(env)
    status, headers, body = @app.call(env)
    path = env["PATH_INFO"].to_s
    if VERIFY_PATH.match?(path) || PASSWORD_EDIT_PATH.match?(path)
      set_header(headers, "cache-control", "no-store")
      set_header(headers, "referrer-policy", self.class.referrer_policy(env["QUERY_STRING"]))
    elsif PASSWORD_PATH.match?(path) && PASSWORD_UPDATE_METHODS.include?(env["REQUEST_METHOD"])
      set_header(headers, "cache-control", "no-store")
      set_header(headers, "referrer-policy", "same-origin")
    end
    [ status, headers, body ]
  end

  private

  def set_header(headers, name, value)
    if headers.is_a?(Rack::Headers)
      headers[name] = value
    else
      headers.delete_if { |k, _| k.casecmp?(name) }
      headers[name] = value
    end
  end
end
