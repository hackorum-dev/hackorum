# frozen_string_literal: true

require "base64"
require "digest"
require "securerandom"
require "uri"

class CspPolicy
  DEFAULT_MODE = "report_only".freeze
  ALLOWED_MODES = %w[report_only enforce].freeze
  DEFAULT_UMAMI_HOST = "https://umami.hackorum.dev".freeze
  REPORT_URI = "/csp-reports".freeze
  LETTER_OPENER_PATH = %r{\A/letter_opener(?:/|\z)}
  HOST_REGEX = /\A[a-zA-Z0-9.\-:\[\]]+\z/

  STATIC_POLICY = (
    "default-src 'none'; " \
    "style-src 'unsafe-inline'; " \
    "img-src 'self'; " \
    "object-src 'none'; " \
    "base-uri 'none'; " \
    "form-action 'none'; " \
    "frame-ancestors 'none'; " \
    "report-uri #{REPORT_URI}"
  ).freeze

  State = Data.define(:mode, :report_only, :header_name, :umami_origin, :bot_guard_script_hash, :busy_policy, :static_policy)

  class StaticHtml < ActionDispatch::Static
    def call(env)
      if (response = @file_handler.attempt(env))
        status, headers, = response
        if status != 304 && CspPolicy.html_response?(headers)
          headers[CspPolicy.header_name] ||= CspPolicy.static_policy
        end
        return response
      end

      @app.call(env)
    end
  end

  class << self
    def current
      @current || configure!(Rails.application)
    end

    def header_name = current.header_name
    def busy_policy = current.busy_policy
    def static_policy = current.static_policy
    def report_only? = current.report_only
    def mode = current.mode

    def html_response?(headers)
      return false unless headers

      ct = headers["content-type"] || headers["Content-Type"]
      ct.to_s.downcase.start_with?("text/html")
    end

    def parse_mode(env = ENV)
      raw = env["CSP_MODE"]
      return DEFAULT_MODE if raw.nil? || raw == ""
      return raw if ALLOWED_MODES.include?(raw)

      raise ArgumentError, "CSP_MODE must be one of #{ALLOWED_MODES.join(', ')}, got #{raw.inspect}"
    end

    def parse_umami_origin(env = ENV)
      return nil unless env["UMAMI_WEBSITE_ID"].to_s.strip.present?

      raw = env["UMAMI_HOST"].to_s.strip
      raw = DEFAULT_UMAMI_HOST if raw.empty?
      uri = URI.parse(raw)
      unless uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.nil? && HOST_REGEX.match?(uri.host)
        raise ArgumentError, "UMAMI_HOST must be an http(s) origin, got #{raw.inspect}"
      end

      port = uri.port && uri.port != uri.default_port ? ":#{uri.port}" : ""
      "#{uri.scheme.downcase}://#{uri.host.downcase}#{port}".freeze
    rescue URI::InvalidURIError
      raise ArgumentError, "UMAMI_HOST is not a valid URI: #{raw.inspect}"
    end

    def build_state(env = ENV)
      mode = parse_mode(env)
      report_only = (mode == "report_only")
      header_name = (
        report_only ? ActionDispatch::Constants::CONTENT_SECURITY_POLICY_REPORT_ONLY
                    : ActionDispatch::Constants::CONTENT_SECURITY_POLICY
      ).freeze
      umami_origin = parse_umami_origin(env)
      script_hash = "sha256-#{Base64.strict_encode64(Digest::SHA256.digest(BotGuard.check_script))}".freeze
      busy_policy = (
        "default-src 'none'; " \
        "script-src '#{script_hash}'; " \
        "style-src 'unsafe-inline'; " \
        "img-src 'self'; " \
        "worker-src blob:; " \
        "connect-src 'self'; " \
        "object-src 'none'; " \
        "base-uri 'none'; " \
        "form-action 'none'; " \
        "frame-ancestors 'none'; " \
        "report-uri #{REPORT_URI}"
      ).freeze

      State.new(
        mode: mode.freeze,
        report_only: report_only,
        header_name: header_name,
        umami_origin: umami_origin,
        bot_guard_script_hash: script_hash,
        busy_policy: busy_policy,
        static_policy: STATIC_POLICY
      )
    end

    def apply_directives(policy, state, development: Rails.env.development?)
      policy.default_src :self
      policy.base_uri :none
      policy.object_src :none

      if development
        letter_opener_frame = lambda do
          req = respond_to?(:request) ? request : self
          LETTER_OPENER_PATH.match?(req.path) ? :self : :none
        end
        policy.frame_src letter_opener_frame
        policy.frame_ancestors letter_opener_frame
      else
        policy.frame_src :none
        policy.frame_ancestors :none
      end

      policy.form_action :self, "https://accounts.google.com"

      script_sources = [ :self, state.bot_guard_script_hash ]
      script_sources << state.umami_origin if state.umami_origin
      policy.script_src(*script_sources)

      policy.style_src :self, :unsafe_inline
      policy.font_src :self
      policy.img_src :self, :data, "https://www.gravatar.com", "https://secure.gravatar.com"

      connect_sources = [ :self ]
      connect_sources << state.umami_origin if state.umami_origin
      policy.connect_src(*connect_sources)

      policy.worker_src :self, :blob
      policy.report_uri REPORT_URI
    end

    def configure!(app = Rails.application, env: ENV, development: Rails.env.development?)
      state = build_state(env)
      nonce_generator = ->(_request) { SecureRandom.base64(16) }
      nonce_directives = %w[script-src].freeze

      app.config.content_security_policy do |policy|
        apply_directives(policy, state, development: development)
      end
      policy = app.config.content_security_policy
      app.config.content_security_policy_report_only = state.report_only
      app.config.content_security_policy_nonce_generator = nonce_generator
      app.config.content_security_policy_nonce_directives = nonce_directives

      if app.instance_variable_defined?(:@app_env_config) && (env_config = app.instance_variable_get(:@app_env_config))
        env_config["action_dispatch.content_security_policy"] = policy
        env_config["action_dispatch.content_security_policy_report_only"] = state.report_only
        env_config["action_dispatch.content_security_policy_nonce_generator"] = nonce_generator
        env_config["action_dispatch.content_security_policy_nonce_directives"] = nonce_directives
      end

      @current = state
    end
  end
end
