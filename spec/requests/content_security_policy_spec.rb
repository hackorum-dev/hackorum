# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Content Security Policy", type: :request do
  around do |example|
    example.run
  ensure
    CspPolicy.configure!(Rails.application, env: ENV)
  end

  def parse_directives(header)
    header.to_s.split(";").each_with_object({}) do |part, hash|
      tokens = part.strip.split(/\s+/)
      next if tokens.empty?

      hash[tokens.first] = tokens[1..]
    end
  end

  def expected_bot_guard_hash
    "sha256-#{Base64.strict_encode64(Digest::SHA256.digest(BotGuard.check_script))}"
  end

  describe "CSP_MODE configuration" do
    it "defaults to report_only when unset or empty and sends Content-Security-Policy-Report-Only" do
      [ {}, { "CSP_MODE" => "" } ].each do |env|
        CspPolicy.configure!(Rails.application, env: env)
        get root_path

        expect(response).to have_http_status(:ok)
        expect(response.headers["Content-Security-Policy-Report-Only"]).to be_present
        expect(response.headers["Content-Security-Policy"]).to be_nil
      end
    end

    it "sends Content-Security-Policy when CSP_MODE=enforce" do
      CspPolicy.configure!(Rails.application, env: { "CSP_MODE" => "enforce" })
      get root_path

      expect(response).to have_http_status(:ok)
      expect(response.headers["Content-Security-Policy"]).to be_present
      expect(response.headers["Content-Security-Policy-Report-Only"]).to be_nil
    end

    it "raises ArgumentError for any invalid non-empty CSP_MODE including whitespace" do
      [ "bogus", "on", " ", "\t", " enforce ", " report_only" ].each do |bad_mode|
        expect { CspPolicy.parse_mode({ "CSP_MODE" => bad_mode }) }.to raise_error(ArgumentError, /CSP_MODE/)
        expect { CspPolicy.configure!(Rails.application, env: { "CSP_MODE" => bad_mode }) }.to raise_error(ArgumentError, /CSP_MODE/)
      end
    end
  end

  describe "application-wide directives, nonces, and Umami handling" do
    it "sets strict directives without UMAMI_WEBSITE_ID and emits per-request nonces without session or csp-nonce meta" do
      CspPolicy.configure!(Rails.application, env: { "CSP_MODE" => "enforce" })
      session_key = Rails.application.config.session_options[:key]

      get root_path
      first_header = response.headers["Content-Security-Policy"]
      first_body = response.body
      expect(response.headers["Set-Cookie"].to_s).not_to include(session_key)

      get root_path
      second_header = response.headers["Content-Security-Policy"]
      expect(response.headers["Set-Cookie"].to_s).not_to include(session_key)

      d1 = parse_directives(first_header)
      d2 = parse_directives(second_header)

      expect(d1["default-src"]).to eq([ "'self'" ])
      expect(d1["base-uri"]).to eq([ "'none'" ])
      expect(d1["object-src"]).to eq([ "'none'" ])
      expect(d1["frame-src"]).to eq([ "'none'" ])
      expect(d1["frame-ancestors"]).to eq([ "'none'" ])
      expect(d1["form-action"]).to eq([ "'self'", "https://accounts.google.com" ])
      expect(d1["style-src"]).to eq([ "'self'", "'unsafe-inline'" ])
      expect(d1["font-src"]).to eq([ "'self'" ])
      expect(d1["img-src"]).to eq([ "'self'", "data:", "https://www.gravatar.com", "https://secure.gravatar.com" ])
      expect(d1["connect-src"]).to eq([ "'self'" ])
      expect(d1["worker-src"]).to eq([ "'self'", "blob:" ])
      expect(d1["report-uri"]).to eq([ "/csp-reports" ])

      expect(d1["script-src"]).to include("'self'", "'#{expected_bot_guard_hash}'")
      expect(d1["script-src"]).not_to include("'unsafe-inline'", "'unsafe-eval'")
      expect(d1["script-src"].none? { |s| s.include?("umami") }).to be(true)

      nonce1 = d1["script-src"].find { |s| s.start_with?("'nonce-") }&.delete_prefix("'nonce-")&.delete_suffix("'")
      nonce2 = d2["script-src"].find { |s| s.start_with?("'nonce-") }&.delete_prefix("'nonce-")&.delete_suffix("'")
      expect(nonce1).to be_present
      expect(nonce2).to be_present
      expect(nonce1).not_to eq(nonce2)
      expect(Base64.strict_decode64(nonce1).bytesize).to eq(16)

      doc = Nokogiri::HTML5(first_body)
      expect(doc.at_css('meta[name="csp-nonce"]')).to be_nil

      inline_scripts = doc.css("script:not([src])")
      expect(inline_scripts).not_to be_empty
      inline_scripts.each do |script|
        if script["data-hk-mode"] == "page"
          expect(script.text).to eq(BotGuard.check_script)
        else
          expect(script["nonce"]).to eq(nonce1)
        end
      end
    end

    it "includes parsed Umami origin in script-src and connect-src only when UMAMI_WEBSITE_ID is set" do
      CspPolicy.configure!(
        Rails.application,
        env: { "CSP_MODE" => "enforce", "UMAMI_WEBSITE_ID" => "site-1", "UMAMI_HOST" => "https://stats.example.org:8443/subpath" }
      )
      with_env("UMAMI_WEBSITE_ID" => "site-1", "UMAMI_HOST" => "https://stats.example.org:8443") do
        get root_path
      end

      directives = parse_directives(response.headers["Content-Security-Policy"])
      expect(directives["script-src"]).to include("https://stats.example.org:8443")
      expect(directives["connect-src"]).to include("https://stats.example.org:8443")

      nonce = directives["script-src"].find { |s| s.start_with?("'nonce-") }.delete_prefix("'nonce-").delete_suffix("'")
      doc = Nokogiri::HTML5(response.body)
      before_send = doc.css("script:not([src])").find { |s| s.text.include?("hkUmamiBeforeSend") }
      expect(before_send).to be_present
      expect(before_send["nonce"]).to eq(nonce)
    end

    it "validates UMAMI_HOST when UMAMI_WEBSITE_ID is set" do
      [ "javascript:alert(1)", "https://bad host/", "https://evil.com;script-src", "https://evil.com,foo" ].each do |bad_host|
        expect {
          CspPolicy.parse_umami_origin({ "UMAMI_WEBSITE_ID" => "site-1", "UMAMI_HOST" => bad_host })
        }.to raise_error(ArgumentError, /UMAMI_HOST/)
      end
    end

    it "relaxes frame-src and frame-ancestors to 'self' only for /letter_opener in development" do
      CspPolicy.configure!(Rails.application, env: { "CSP_MODE" => "enforce" }, development: true)
      policy = Rails.application.config.content_security_policy

      dev_lo_root = parse_directives(policy.build(ActionDispatch::TestRequest.create("PATH_INFO" => "/letter_opener")))
      dev_lo = parse_directives(policy.build(ActionDispatch::TestRequest.create("PATH_INFO" => "/letter_opener/1")))
      dev_sibling = parse_directives(policy.build(ActionDispatch::TestRequest.create("PATH_INFO" => "/letter_opener_other")))
      dev_other = parse_directives(policy.build(ActionDispatch::TestRequest.create("PATH_INFO" => "/topics")))

      expect(dev_lo_root["frame-src"]).to eq([ "'self'" ])
      expect(dev_lo_root["frame-ancestors"]).to eq([ "'self'" ])
      expect(dev_lo["frame-src"]).to eq([ "'self'" ])
      expect(dev_lo["frame-ancestors"]).to eq([ "'self'" ])
      expect(dev_sibling["frame-src"]).to eq([ "'none'" ])
      expect(dev_sibling["frame-ancestors"]).to eq([ "'none'" ])
      expect(dev_other["frame-src"]).to eq([ "'none'" ])
      expect(dev_other["frame-ancestors"]).to eq([ "'none'" ])
    end
  end

  describe "cached HTML actions with CSP nonces" do
    it "serves ApiDocsController#show with Cache-Control: private, omits CSP on 304, and invalidates ETag on mode or policy change" do
      CspPolicy.configure!(Rails.application, env: { "CSP_MODE" => "report_only" })

      get api_docs_path
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to eq("max-age=3600, private")
      expect(response.headers["Content-Security-Policy-Report-Only"]).to be_present
      etag_report_only = response.headers["ETag"]
      expect(etag_report_only).to be_present

      get api_docs_path, headers: { "If-None-Match" => etag_report_only }
      expect(response).to have_http_status(:not_modified)
      expect(response.headers["Content-Security-Policy-Report-Only"]).to be_nil
      expect(response.headers["Content-Security-Policy"]).to be_nil

      # Switching CSP_MODE invalidates the ETag and returns 200 with the enforce header
      CspPolicy.configure!(Rails.application, env: { "CSP_MODE" => "enforce" })
      get api_docs_path, headers: { "If-None-Match" => etag_report_only }
      expect(response).to have_http_status(:ok)
      expect(response.headers["Content-Security-Policy"]).to be_present
      expect(response.headers["Content-Security-Policy-Report-Only"]).to be_nil
      etag_enforce = response.headers["ETag"]
      expect(etag_enforce).not_to eq(etag_report_only)

      # Changing directives (e.g. enabling Umami) also invalidates the ETag
      CspPolicy.configure!(Rails.application, env: { "CSP_MODE" => "enforce", "UMAMI_WEBSITE_ID" => "site-1" })
      get api_docs_path, headers: { "If-None-Match" => etag_enforce }
      expect(response).to have_http_status(:ok)
      expect(response.headers["Content-Security-Policy"]).to include("https://umami.hackorum.dev")
      expect(response.headers["ETag"]).not_to eq(etag_enforce)
    end

    it "serves TopicsController#message_batch with Cache-Control: private" do
      creator = create(:alias)
      topic = create(:topic, creator: creator)
      message = create(:message, topic: topic, sender: creator, reply_to: nil)

      get message_batch_topic_path(topic, ids: message.id)

      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("private")
      expect(response.headers["Cache-Control"]).not_to include("public")
    end
  end

  describe "middleware, static HTML, and exception HTML policies" do
    let(:chrome) { "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Safari/537.36" }
    let(:old_chrome) { "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/40.0.0.0 Safari/537.36" }

    let(:expected_busy_policy) do
      "default-src 'none'; script-src '#{expected_bot_guard_hash}'; style-src 'unsafe-inline'; " \
      "img-src 'self'; worker-src blob:; connect-src 'self'; object-src 'none'; base-uri 'none'; " \
      "form-action 'none'; frame-ancestors 'none'; report-uri /csp-reports"
    end

    let(:expected_static_policy) do
      "default-src 'none'; style-src 'unsafe-inline'; img-src 'self'; object-src 'none'; " \
      "base-uri 'none'; form-action 'none'; frame-ancestors 'none'; report-uri /csp-reports"
    end

    %w[report_only enforce].each do |mode|
      context "in #{mode} mode" do
        let(:header_name) { mode == "enforce" ? "Content-Security-Policy" : "Content-Security-Policy-Report-Only" }
        let(:other_header) { mode == "enforce" ? "Content-Security-Policy-Report-Only" : "Content-Security-Policy" }

        before do
          CspPolicy.configure!(Rails.application, env: { "CSP_MODE" => mode })
        end

        it "attaches the frozen busy policy on BotGuard 503 for all 4 check/wait x reload variants" do
          expect(CspPolicy.busy_policy).to be_frozen
          expect(CspPolicy.busy_policy).to eq(expected_busy_policy)

          BotGuard.reset!(BotGuard::Settings.from_env({}, max_threads: 5))
          2.times { BotGuard.state.slots.acquire(:untrusted, low: false) }
          2.times { BotGuard.state.slots.acquire(:regular, low: false) }

          # 1. check + reload: true (GET unverified)
          get "/", headers: { "User-Agent" => chrome }
          expect(response).to have_http_status(:service_unavailable)
          expect(response.body).to include('data-hk-mode="check"')
          expect(response.body).not_to include('data-hk-reload="false"')
          expect(response.headers[header_name]).to eq(expected_busy_policy)
          expect(response.headers[other_header]).to be_nil

          # 2. check + reload: false (POST unverified)
          post "/notes", headers: { "User-Agent" => chrome }
          expect(response).to have_http_status(:service_unavailable)
          expect(response.body).to include('data-hk-mode="check" data-hk-reload="false"')
          expect(response.headers[header_name]).to eq(expected_busy_policy)
          expect(response.headers[other_header]).to be_nil

          # 3. wait + reload: true (GET verified regular when regular cap is full)
          verify_cookie!
          get "/", headers: { "User-Agent" => chrome }
          expect(response).to have_http_status(:service_unavailable)
          expect(response.body).to include('data-hk-mode="wait"')
          expect(response.body).not_to include('data-hk-reload="false"')
          expect(response.headers[header_name]).to eq(expected_busy_policy)
          expect(response.headers[other_header]).to be_nil

          # 4. wait + reload: false (POST verified regular when regular cap is full)
          post "/notes", headers: { "User-Agent" => chrome }
          expect(response).to have_http_status(:service_unavailable)
          expect(response.body).to include('data-hk-mode="wait" data-hk-reload="false"')
          expect(response.headers[header_name]).to eq(expected_busy_policy)
          expect(response.headers[other_header]).to be_nil
        end

        it "attaches the frozen static no-script policy on BotGuard 406" do
          expect(CspPolicy.static_policy).to be_frozen
          expect(CspPolicy.static_policy).to eq(expected_static_policy)

          BotGuard.reset!(BotGuard::Settings.from_env({}, max_threads: 5))
          get "/", headers: { "User-Agent" => old_chrome }

          expect(response).to have_http_status(:not_acceptable)
          expect(response.headers[header_name]).to eq(expected_static_policy)
          expect(response.headers[other_header]).to be_nil
        end

        it "attaches the frozen static no-script policy on PendingMigrationCatcher 503" do
          catcher = PendingMigrationCatcher.new(->(_env) { raise ActiveRecord::PendingMigrationError.new("pending") })
          status, headers, = catcher.call(Rack::MockRequest.env_for("/"))

          expect(status).to eq(503)
          expect(headers[header_name.downcase]).to eq(expected_static_policy)
          expect(headers[other_header.downcase]).to be_nil
        end

        it "attaches the static no-script policy on static /404.html (200) and skips it on 304 and non-HTML files" do
          get "/404.html"
          expect(response).to have_http_status(:ok)
          expect(response.headers[header_name]).to eq(expected_static_policy)
          expect(response.headers[other_header]).to be_nil

          last_modified = response.headers["Last-Modified"]
          get "/404.html", headers: { "If-Modified-Since" => last_modified }
          expect(response).to have_http_status(:not_modified)
          expect(response.headers[header_name]).to be_nil
          expect(response.headers[other_header]).to be_nil

          get "/robots.txt"
          expect(response).to have_http_status(:ok)
          expect(response.headers[header_name]).to be_nil
        end

        it "attaches the static no-script policy on unmapped HTML routes via ShowExceptions -> ApiExceptionsApp -> PublicExceptions" do
          env_config = Rails.application.env_config
          old_local = env_config["action_dispatch.show_detailed_exceptions"]
          old_show = env_config["action_dispatch.show_exceptions"]
          env_config["action_dispatch.show_detailed_exceptions"] = false
          env_config["action_dispatch.show_exceptions"] = :all

          begin
            get "/this-route-does-not-exist-csp-test", headers: { "Accept" => "text/html" }

            expect(response).to have_http_status(:not_found)
            expect(response.media_type).to eq("text/html")
            expect(response.headers[header_name]).to eq(expected_static_policy)
            expect(response.headers[other_header]).to be_nil
          ensure
            env_config["action_dispatch.show_detailed_exceptions"] = old_local
            env_config["action_dispatch.show_exceptions"] = old_show
          end
        end
      end
    end
  end

  describe "PgHero routes and admin layout link" do
    it "serves PgHero with CSP header and nonced inline scripts, and marks admin sidebar link turbo: false" do
      CspPolicy.configure!(Rails.application, env: { "CSP_MODE" => "enforce" })
      admin = create(:user, password: "secretpassword", password_confirmation: "secretpassword", admin: true, username: "csp_admin")
      al = create(:alias, user: admin, person: admin.person, email: "csp-admin@example.com", verified_at: Time.current)
      admin.person.update!(default_alias_id: al.id)
      allow_any_instance_of(PgHero::Database).to receive(:query_stats_readable?).and_return(false)

      post session_path, params: { email: "csp-admin@example.com", password: "secretpassword" }
      expect(response).to redirect_to(root_path)

      get admin_root_path
      expect(response).to have_http_status(:ok)
      admin_doc = Nokogiri::HTML5(response.body)
      pghero_link = admin_doc.css("a").find { |a| a["href"].to_s.match?(%r{\A/admin/pghero/?\z}) }
      expect(pghero_link).to be_present
      expect(pghero_link["data-turbo"]).to eq("false")

      get "/admin/pghero"
      expect(response).to have_http_status(:ok)
      header = response.headers["Content-Security-Policy"]
      expect(header).to be_present
      nonce = parse_directives(header)["script-src"].find { |s| s.start_with?("'nonce-") }.delete_prefix("'nonce-").delete_suffix("'")

      doc = Nokogiri::HTML5(response.body)
      doc.css("script:not([src])").each do |script|
        expect(script["nonce"]).to eq(nonce)
      end
    end
  end

  describe "view and helper hygiene" do
    it "contains no inline event handlers or cdn.jsdelivr.net script tags in views or helpers" do
      handler_regex = /\bon(?:abort|blur|cancel|canplay|change|click|close|contextmenu|copy|cut|dblclick|drag|drop|ended|error|focus|input|invalid|keydown|keypress|keyup|load|mousedown|mouseenter|mouseleave|mousemove|mouseout|mouseover|mouseup|paste|pause|play|reset|resize|scroll|select|submit|toggle|touchstart|touchend|wheel)\s*[=:]/i

      files = Dir.glob(Rails.root.join("app/{views,helpers}/**/*")).select { |f| File.file?(f) }
      files.each do |file|
        content = File.read(file)
        expect(content).not_to match(handler_regex), "inline event handler found in #{file}"
        expect(content).not_to include("cdn.jsdelivr.net"), "CDN jsdelivr reference found in #{file}"
      end
    end
  end
end
