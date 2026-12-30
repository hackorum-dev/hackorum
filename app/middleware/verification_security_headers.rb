# frozen_string_literal: true

class VerificationSecurityHeaders
  VERIFY_PATH = %r{\A/verify/?\z}

  def initialize(app)
    @app = app
  end

  def call(env)
    status, headers, body = @app.call(env)
    if VERIFY_PATH.match?(env["PATH_INFO"].to_s)
      set_header(headers, "cache-control", "no-store")
      set_header(headers, "referrer-policy", "no-referrer")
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
