# frozen_string_literal: true

require "rails_helper"

RSpec.describe "CSP violation reporting endpoint", type: :request do
  let(:legacy_payload) do
    {
      "csp-report" => {
        "document-uri" => "https://user:pass@hackorum.dev/verify?token=SECRET_TOKEN#frag",
        "referrer" => "https://secret.referrer.example/path?k=v",
        "violated-directive" => "script-src 'self' 'nonce-TOPSECRETNONCE'",
        "effective-directive" => "script-src-elem",
        "original-policy" => "default-src 'self'; script-src 'self' 'nonce-TOPSECRETNONCE'",
        "disposition" => "enforce",
        "blocked-uri" => "https://evil.example:8443/xss.js?a=1#b",
        "source-file" => "https://hackorum.dev/topics/1?q=hidden",
        "line-number" => 42,
        "column-number" => 7,
        "script-sample" => "alert('SECRET_SAMPLE')"
      }
    }.to_json
  end

  let(:reporting_api_payload) do
    [
      {
        "type" => "deprecation",
        "body" => { "id" => "deprecated-api" }
      },
      {
        "type" => "csp-violation",
        "body" => {
          "documentURL" => "https://hackorum.dev/topics/search?q=private",
          "effectiveDirective" => "img-src",
          "disposition" => "report",
          "blockedURL" => "data:image/png;base64,iVBORw0KGgo=",
          "sourceFile" => "https://hackorum.dev/assets/app.js?v=1",
          "lineNumber" => 10,
          "columnNumber" => 3,
          "sample" => "SECRET_SAMPLE_2",
          "originalPolicy" => "default-src 'self'; script-src 'nonce-SECRET2'"
        }
      }
    ].to_json
  end

  around do |example|
    old_store = Rack::Attack.cache.store
    Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new
    CspReports.reset_log_limiter!
    example.run
  ensure
    Rack::Attack.cache.store = old_store
    CspReports.reset_log_limiter!
  end

  def counting_input(bytes)
    Class.new do
      attr_reader :bytes_read

      def initialize(data)
        @io = StringIO.new(data.b)
        @bytes_read = 0
      end

      def read(length = nil, outbuf = nil)
        chunk = length ? @io.read(length) : @io.read
        @bytes_read += chunk.bytesize if chunk
        if outbuf && chunk
          outbuf.replace(chunk)
        else
          chunk
        end
      end

      def gets = @io.gets
      def each(&blk) = @io.each(&blk)
      def rewind = @io.rewind
      def close = @io.close
    end.new(bytes)
  end

  def call_full_stack(method:, path:, content_type: nil, body: "", cookie: nil, remote_addr: "198.51.100.10")
    input = counting_input(body)
    env = Rack::MockRequest.env_for("http://www.example.com/", method: method, input: input)
    env["PATH_INFO"] = path
    env["CONTENT_TYPE"] = content_type if content_type
    env["CONTENT_LENGTH"] = body.bytesize.to_s if method == "POST"
    env["HTTP_COOKIE"] = cookie if cookie
    env["REMOTE_ADDR"] = remote_addr
    status, headers, response_body = Rails.application.call(env)
    response_body.close if response_body.respond_to?(:close)
    [ status, headers, env, input ]
  end

  describe "valid payloads and content types" do
    it "accepts application/csp-report with 204 and no-store" do
      post "/csp-reports", params: legacy_payload, headers: { "CONTENT_TYPE" => "application/csp-report" }

      expect(response).to have_http_status(:no_content)
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(response.body).to be_empty
    end

    it "accepts application/reports+json with charset parameter" do
      allow(Rails.logger).to receive(:warn).and_call_original

      post "/csp-reports", params: reporting_api_payload,
           headers: { "CONTENT_TYPE" => "application/reports+json; charset=utf-8" }

      expect(response).to have_http_status(:no_content)
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(Rails.logger).to have_received(:warn).with(
        "csp_violation disposition=report directive=img-src document_uri=https://hackorum.dev/topics/search " \
        "blocked_uri=data source_file=https://hackorum.dev/assets/app.js line=10 col=3"
      ).once
    end

    it "accepts application/json" do
      post "/csp-reports", params: legacy_payload, headers: { "CONTENT_TYPE" => "application/json" }

      expect(response).to have_http_status(:no_content)
      expect(response.headers["Cache-Control"]).to eq("no-store")
    end

    it "caps Reporting API batches at 10 csp-violation items and ignores non-CSP items" do
      logged = []
      allow(Rails.logger).to receive(:warn) { |msg| logged << msg if msg.start_with?("csp_violation ") }

      items = [ { "type" => "intervention", "body" => { "id" => "x" } } ] +
        Array.new(15) { |i| { "type" => "csp-violation", "body" => { "effectiveDirective" => "script-src", "disposition" => "enforce", "lineNumber" => i } } }

      post "/csp-reports", params: items.to_json, headers: { "CONTENT_TYPE" => "application/reports+json" }

      expect(response).to have_http_status(:no_content)
      expect(logged.size).to eq(10)
    end
  end

  describe "path matching and HTTP methods" do
    it "handles /csp-reports/ identically to /csp-reports" do
      post "/csp-reports/", params: legacy_payload, headers: { "CONTENT_TYPE" => "application/csp-report" }

      expect(response).to have_http_status(:no_content)
      expect(response.headers["Cache-Control"]).to eq("no-store")
    end

    it "does not match /csp-reports.json or slash-collapsed variants (falls through to 404)" do
      [ "/csp-reports.json", "//csp-reports", "/csp-reports//", "///csp-reports/" ].each do |path|
        status, = call_full_stack(
          method: "POST",
          path: path,
          content_type: "application/csp-report",
          body: legacy_payload,
          remote_addr: "198.51.100.91"
        )
        expect(status).to eq(404), "expected 404 for #{path}"
      end

      # Slash-collapsed variants do not burn the csp/ip quota for /csp-reports
      31.times do
        status, = call_full_stack(
          method: "POST",
          path: "//csp-reports",
          content_type: "application/csp-report",
          body: legacy_payload,
          remote_addr: "198.51.100.92"
        )
        expect(status).to eq(404)
      end

      status, = call_full_stack(
        method: "POST",
        path: "/csp-reports",
        content_type: "application/csp-report",
        body: legacy_payload,
        remote_addr: "198.51.100.92"
      )
      expect(status).to eq(204)
    end

    it "rejects non-POST methods on /csp-reports and /csp-reports/ with 405 and Allow: POST" do
      [ "/csp-reports", "/csp-reports/" ].each do |path|
        get path
        expect(response).to have_http_status(:method_not_allowed)
        expect(response.headers["Allow"]).to eq("POST")
        expect(response.headers["Cache-Control"]).to eq("no-store")
      end
    end
  end

  describe "request validation and rack.input read bounds" do
    it "reads 0 bytes on unsupported application/x-www-form-urlencoded POST (SiteMethodOverride skipped)" do
      status, headers, _env, input = call_full_stack(
        method: "POST",
        path: "/csp-reports",
        content_type: "application/x-www-form-urlencoded",
        body: "_method=DELETE&foo=#{'x' * 4000}"
      )

      expect(status).to eq(415)
      expect(headers["cache-control"]).to eq("no-store")
      expect(input.bytes_read).to eq(0)
    end

    it "reads 0 bytes on non-POST method" do
      status, headers, _env, input = call_full_stack(
        method: "PUT",
        path: "/csp-reports",
        content_type: "application/json",
        body: legacy_payload
      )

      expect(status).to eq(405)
      expect(headers["allow"]).to eq("POST")
      expect(headers["cache-control"]).to eq("no-store")
      expect(input.bytes_read).to eq(0)
    end

    it "reads at most 8193 bytes and returns 413 on oversized application/json" do
      oversized = { "csp-report" => { "blocked-uri" => "a" * 20_000 } }.to_json

      status, headers, _env, input = call_full_stack(
        method: "POST",
        path: "/csp-reports",
        content_type: "application/json",
        body: oversized
      )

      expect(status).to eq(413)
      expect(headers["cache-control"]).to eq("no-store")
      expect(input.bytes_read).to eq(8193)
    end

    it "accepts exactly 8192 bytes and rejects 8193 bytes" do
      base = '{"csp-report":{"effective-directive":"script-src","disposition":"report","blocked-uri":"inline"}}'
      pad_8192 = base.sub("}", "#{' ' * (8192 - base.bytesize)}}")
      expect(pad_8192.bytesize).to eq(8192)

      post "/csp-reports", params: pad_8192, headers: { "CONTENT_TYPE" => "application/csp-report" }
      expect(response).to have_http_status(:no_content)

      pad_8193 = base.sub("}", "#{' ' * (8193 - base.bytesize)}}")
      expect(pad_8193.bytesize).to eq(8193)

      post "/csp-reports", params: pad_8193, headers: { "CONTENT_TYPE" => "application/csp-report" }
      expect(response).to have_http_status(:content_too_large)
      expect(response.headers["Cache-Control"]).to eq("no-store")
    end

    it "returns 400 with no-store on invalid UTF-8 without raising" do
      bad_utf8 = "{\"csp-report\":{\"blocked-uri\":\"\xFF\xFE\"}}".b

      status, headers, _env, _input = call_full_stack(
        method: "POST",
        path: "/csp-reports",
        content_type: "application/json",
        body: bad_utf8
      )

      expect(status).to eq(400)
      expect(headers["cache-control"]).to eq("no-store")
    end

    it "returns 400 with no-store on malformed JSON and invalid structures" do
      invalid_bodies = [
        "{not json",
        '{/* comment */"csp-report":{}}',
        "// line comment\n{\"csp-report\":{}}",
        '"just a string"',
        "123",
        "null",
        "{}",
        '{"csp-report":"not-a-hash"}',
        "[]",
        '["not-a-hash"]',
        '[{"type":"csp-violation","body":"not-a-hash"}]',
        '[{"no_type":1}]'
      ]

      invalid_bodies.each do |body|
        post "/csp-reports", params: body, headers: { "CONTENT_TYPE" => "application/json" }
        expect(response).to have_http_status(:bad_request), "expected 400 for #{body.inspect}"
        expect(response.headers["Cache-Control"]).to eq("no-store")
      end
    end
  end

  describe "debug logging safety and URI sanitization" do
    it "never logs Parameters:, raw_post, original-policy, referrer, or script-sample at DEBUG level" do
      io = StringIO.new
      debug_logger = ActiveSupport::TaggedLogging.new(ActiveSupport::Logger.new(io, level: Logger::DEBUG))
      old_logger = Rails.logger
      Rails.logger = debug_logger

      begin
        post "/csp-reports", params: legacy_payload, headers: { "CONTENT_TYPE" => "application/json" }
        expect(response).to have_http_status(:no_content)

        post "/csp-reports", params: '{"csp-report":{"original-policy":"NONCE_BROKEN_JSON"',
             headers: { "CONTENT_TYPE" => "application/json" }
        expect(response).to have_http_status(:bad_request)
      ensure
        Rails.logger = old_logger
      end

      output = io.string
      expect(output).to include("csp_violation disposition=enforce directive=script-src-elem")
      expect(output).to include("document_uri=https://hackorum.dev/verify")
      expect(output).to include("blocked_uri=https://evil.example:8443/xss.js")
      expect(output).to include("source_file=https://hackorum.dev/topics/1")
      expect(output).not_to include("Parameters:")
      expect(output).not_to include("raw_post")
      expect(output).not_to include("TOPSECRETNONCE")
      expect(output).not_to include("NONCE_BROKEN_JSON")
      expect(output).not_to include("SECRET_TOKEN")
      expect(output).not_to include("secret.referrer.example")
      expect(output).not_to include("SECRET_SAMPLE")
      expect(output).not_to include("user:pass")
      expect(output).not_to include("q=hidden")
    end

    it "sanitizes URIs, preserves bare CSP3 tokens, omits blank/non-string fields, and strips control chars" do
      lines = []
      allow(Rails.logger).to receive(:warn) { |msg| lines << msg if msg.start_with?("csp_violation ") }

      cases = [
        {
          "disposition" => "report",
          "violated-directive" => "Script-Src 'self' 'nonce-xyz'",
          "document-uri" => "https://hackorum.dev/topics\r\nFAKE=1?token=secret",
          "blocked-uri" => "data",
          "source-file" => "blob",
          "line-number" => 0,
          "column-number" => -5
        },
        {
          "disposition" => 123,
          "effective-directive" => "bad;directive",
          "document-uri" => "about",
          "blocked-uri" => "data:text/html,<script>alert(1)</script>",
          "source-file" => "chrome-extension://abcdef/script.js"
        },
        {
          "disposition" => "enforce",
          "effective-directive" => "script-src",
          "document-uri" => "",
          "blocked-uri" => { "nested" => "object" },
          "source-file" => [ "array" ],
          "line-number" => "10",
          "column-number" => 12
        },
        {
          "disposition" => "enforce",
          "effective-directive" => "style-src",
          "document-uri" => "   ",
          "blocked-uri" => 42,
          "source-file" => "not a valid uri"
        },
        {
          "disposition" => "enforce",
          "effective-directive" => "script-src",
          "document-uri" => "https://hackorum.dev/#{'a' * 250}",
          "blocked-uri" => "inline",
          "line-number" => 10**500,
          "column-number" => CspReports::MAX_LINE_COL + 1
        }
      ]

      cases.each do |report|
        post "/csp-reports", params: { "csp-report" => report }.to_json,
             headers: { "CONTENT_TYPE" => "application/csp-report" }
        expect(response).to have_http_status(:no_content)
      end

      expect(lines[0]).to eq(
        "csp_violation disposition=report directive=script-src document_uri=https://hackorum.dev/topicsFAKE=1 " \
        "blocked_uri=data source_file=blob line=0"
      )
      expect(lines[1]).to eq(
        "csp_violation disposition=unknown directive=unknown document_uri=about blocked_uri=data source_file=chrome-extension"
      )
      expect(lines[2]).to eq(
        "csp_violation disposition=enforce directive=script-src col=12"
      )
      expect(lines[3]).to eq(
        "csp_violation disposition=enforce directive=style-src source_file=<invalid-uri>"
      )
      doc_field = lines[4].split.find { |f| f.start_with?("document_uri=") }.delete_prefix("document_uri=")
      expect(doc_field.length).to eq(200)
      expect(lines[4]).to include("blocked_uri=inline")
      expect(lines[4]).not_to include("line=")
      expect(lines[4]).not_to include("col=")
    end
  end

  describe "session, cookie, BotGuard, and DB isolation across every outcome" do
    let!(:user) { create(:user, password: "secretpassword123", password_confirmation: "secretpassword123") }

    def signed_in_cookie_header
      create(:alias, user: user, person: user.person, email: "csp-user@example.com", verified_at: Time.current)
      BotGuard.reset!(BotGuard::Settings.from_env({}, max_threads: 5))
      get root_path
      post session_path, params: { email: "csp-user@example.com", password: "secretpassword123" }
      expect(response).to redirect_to(root_path)
      session_key = Rails.application.config.session_options[:key]
      expect(cookies[session_key]).to be_present
      expect(cookies["hk_v"]).to be_present
      "#{session_key}=#{cookies[session_key]}; hk_v=#{cookies['hk_v']}"
    end

    it "performs zero DB queries, never reads session, and never sets cookies on 204, 400, 405, 413, 415, and 429" do
      cookie_header = signed_in_cookie_header

      # Fill all BotGuard slots so non-exempt requests would be shed with 503
      5.times { BotGuard.state.slots.acquire(:member, low: false) }
      2.times { BotGuard.state.slots.acquire(:untrusted, low: false) }

      outcomes = [
        [ "POST", "/csp-reports", "application/csp-report", legacy_payload, 204 ],
        [ "POST", "/csp-reports/", "application/csp-report", legacy_payload, 204 ],
        [ "POST", "/csp-reports", "application/json", "{bad", 400 ],
        [ "GET", "/csp-reports", nil, "", 405 ],
        [ "POST", "/csp-reports", "application/json", '{"csp-report":{"x":"' + ("a" * 9000) + '"}}', 413 ],
        [ "POST", "/csp-reports", "text/plain", "hello", 415 ]
      ]

      outcomes.each do |method, path, ct, body, expected_status|
        status = nil
        headers = nil
        env = nil
        queries = captured_queries do
          status, headers, env, = call_full_stack(
            method: method,
            path: path,
            content_type: ct,
            body: body,
            cookie: cookie_header,
            remote_addr: "198.51.100.50"
          )
        end

        expect(status).to eq(expected_status), "expected #{expected_status} for #{method} #{path} #{ct}"
        expect(queries).to be_empty, "expected 0 queries for #{expected_status}, got #{queries.inspect}"
        expect(headers["set-cookie"]).to be_nil
        expect(env["action_dispatch.request.unsigned_session_cookie"]).to be_nil
      end

      # Exhaust remaining csp/ip quota (30/60s) across both /csp-reports and /csp-reports/
      # and verify throttling even when BOT_GUARD=off
      BotGuard.reset!(BotGuard::Settings.from_env({ "BOT_GUARD" => "off" }, max_threads: 5))
      24.times do |i|
        path = i.even? ? "/csp-reports" : "/csp-reports/"
        status, = call_full_stack(
          method: "POST",
          path: path,
          content_type: "application/csp-report",
          body: legacy_payload,
          cookie: cookie_header,
          remote_addr: "198.51.100.50"
        )
        expect(status).to eq(204)
      end

      status = nil
      headers = nil
      env = nil
      queries = captured_queries do
        status, headers, env, = call_full_stack(
          method: "POST",
          path: "/csp-reports/",
          content_type: "application/csp-report",
          body: legacy_payload,
          cookie: cookie_header,
          remote_addr: "198.51.100.50"
        )
      end

      expect(status).to eq(429)
      expect(headers["retry-after"]).to be_present
      expect(queries).to be_empty
      expect(headers["set-cookie"]).to be_nil
      expect(env["action_dispatch.request.unsigned_session_cookie"]).to be_nil
    end
  end

  describe "cold-stack :page_load migration check isolation" do
    it "runs zero schema_migrations queries and serves 204 on /csp-reports while migrations are pending" do
      pending_error = ActiveRecord::PendingMigrationError.new("pending")
      allow(ActiveRecord::Migration).to receive(:check_pending_migrations).and_raise(pending_error)

      check_pending = PendingMigrationCatcher::CheckPending.new(Rails.application)
      cold_stack = PendingMigrationCatcher.new(check_pending)

      [ "/csp-reports", "/csp-reports/" ].each do |path|
        env = Rack::MockRequest.env_for("http://www.example.com#{path}", method: "POST", input: legacy_payload)
        env["CONTENT_TYPE"] = "application/csp-report"
        env["REMOTE_ADDR"] = "198.51.100.77"

        status = nil
        queries = captured_queries do
          status, _headers, body = cold_stack.call(env)
          body.close if body.respond_to?(:close)
        end

        expect(status).to eq(204)
        expect(queries.grep(/schema_migrations/i)).to be_empty
        expect(queries).to be_empty
      end

      expect(ActiveRecord::Migration).not_to have_received(:check_pending_migrations)

      # First ordinary page request still runs the pending migration check and returns 503
      page_env = Rack::MockRequest.env_for("http://www.example.com/", method: "GET")
      status, _headers, body = cold_stack.call(page_env)
      body.close if body.respond_to?(:close)

      expect(status).to eq(503)
      expect(ActiveRecord::Migration).to have_received(:check_pending_migrations).once
    end
  end

  describe "global log flood cap" do
    it "caps logged lines at 60 per 60s window, keeps returning 204 + incrementing metrics, and logs suppressed count on rollover" do
      now = 1000.0
      CspReports.reset_log_limiter!(CspReports::LogLimiter.new(clock: -> { now }))

      logged = []
      suppressed = []
      allow(Rails.logger).to receive(:warn) do |msg|
        logged << msg if msg.start_with?("csp_violation ")
        suppressed << msg if msg.start_with?("csp_violation_suppressed ")
      end
      allow(CspReports).to receive(:record_metric)

      65.times do |i|
        post "/csp-reports", params: legacy_payload,
             headers: { "CONTENT_TYPE" => "application/csp-report" },
             env: { "REMOTE_ADDR" => "198.51.100.#{i + 1}" }
        expect(response).to have_http_status(:no_content)
      end

      expect(logged.size).to eq(60)
      expect(suppressed).to be_empty
      expect(CspReports).to have_received(:record_metric).exactly(65).times

      now += 61.0
      post "/csp-reports", params: legacy_payload,
           headers: { "CONTENT_TYPE" => "application/csp-report" },
           env: { "REMOTE_ADDR" => "198.51.100.200" }
      expect(response).to have_http_status(:no_content)

      expect(logged.size).to eq(61)
      expect(suppressed).to eq([ "csp_violation_suppressed count=5 window_s=60" ])
    end
  end

  describe "Prometheus directive and disposition mapping" do
    it "maps standard CSP directives to themselves and unknown values to other" do
      %w[
        default-src script-src script-src-elem script-src-attr
        style-src style-src-elem style-src-attr
        img-src font-src connect-src worker-src
        frame-src frame-ancestors form-action base-uri object-src
      ].each do |directive|
        expect(CspReports.metric_directive(directive)).to eq(directive)
      end

      expect(CspReports.metric_directive("navigate-to")).to eq("other")
      expect(CspReports.metric_directive("unknown")).to eq("other")
      expect(CspReports.metric_disposition("report")).to eq("report")
      expect(CspReports.metric_disposition("enforce")).to eq("enforce")
      expect(CspReports.metric_disposition("unknown")).to eq("other")
    end
  end
end
