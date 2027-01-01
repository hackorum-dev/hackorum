require "rails_helper"

RSpec.describe "GET /metrics" do
  it "is not routed when metrics are disabled" do
    skip "metrics enabled in this run" if Hackorum::Metrics.enabled?
    get "/metrics"
    expect(response).to have_http_status(:not_found)
  end

  it "loads no yabeda collectors when metrics are disabled" do
    skip "metrics enabled in this run" if Hackorum::Metrics.enabled?
    expect(defined?(Yabeda::Rails)).to be_nil
    expect(defined?(Yabeda::Prometheus)).to be_nil
  end
end

RSpec.describe "GET /metrics with METRICS_ENABLED=1" do
  it "exposes rails, puma and solid queue series" do
    skip "run with METRICS_ENABLED=1 to exercise the exporter" unless Hackorum::Metrics.enabled?
    get "/up"
    get "/metrics"
    expect(response).to have_http_status(:ok)
    expect(response.content_type).to start_with("text/plain")
    expect(response.body).to include("rails_requests_total")
    expect(response.body).to include("hackorum_solid_queue_ready_jobs")
  end

  it "counts bot guard requests and sheds" do
    skip "run with METRICS_ENABLED=1 to exercise the exporter" unless Hackorum::Metrics.enabled?
    BotGuard.reset!(BotGuard::Settings.from_env({}, max_threads: 5))
    get "/"
    2.times { BotGuard.state.slots.acquire(:untrusted, low: false) }
    get "/"
    get "/metrics"
    expect(response.body).to match(/^hackorum_bot_guard_requests_total\{tier="untrusted"\} [1-9]/)
    expect(response.body).to match(/^hackorum_bot_guard_shed_total\{reason="untrusted_cap",tier="untrusted"\} [1-9]/)
  end

  it "exposes the latest imap sync state update, 0 without one" do
    skip "run with METRICS_ENABLED=1 to exercise the exporter" unless Hackorum::Metrics.enabled?
    get "/metrics"
    expect(response.body).to match(/^hackorum_imap_last_ingest_timestamp_seconds 0(\.0)?$/)

    ImapSyncState.create!(mailbox_label: "INBOX").update_column(:updated_at, Time.zone.at(1_700_000_000))
    ImapSyncState.create!(mailbox_label: "other").update_column(:updated_at, Time.zone.at(1_600_000_000))
    get "/metrics"
    expect(response.body).to match(/^hackorum_imap_last_ingest_timestamp_seconds 1700000000(\.0)?$/)
  end

  it "counts outstanding import failures" do
    skip unless Hackorum::Metrics.enabled?
    ImapAttempt.create!(imap_sync_state: ImapSyncState.for_label, receiver: "test", folder: "INBOX",
      uidvalidity: 1, uid: 3, attempts: 1, stage: "fetch", reason: "missing", failed_at: Time.current)
    get "/metrics"
    expect(response.body).to include("hackorum_imap_failures 1")
  end

  it "removes acknowledged pending alerts from the next scrape" do
    skip unless Hackorum::Metrics.enabled?
    msg = create(:message, state: "pending")
    MailEchoReport.create!(message_id: msg.id, candidate_id: create(:message).id, reason: "unmatched")
    get "/metrics"
    label = %(hackorum_pending_reply{message_id="#{msg.id}"})
    expect(response.body).to include(label)
    MailEchoAcknowledgement.create!(message_id: msg.id, admin_id: create(:user, admin: true).id)
    get "/metrics"
    expect(response.body).not_to include(label)
  end

  it "exposes the list mail check, no refused number until the worker looked" do
    skip "run with METRICS_ENABLED=1 to exercise the exporter" unless Hackorum::Metrics.enabled?
    label = "INBOX-#{SecureRandom.hex(4)}" # the store keeps the values of earlier runs
    state = ImapSyncState.create!(mailbox_label: label)
    get "/metrics"
    expect(response.body).not_to match(/^hackorum_list_mail_refused_messages\{mailbox="#{label}"/)
    expect(response.body).to match(/^hackorum_list_mail_log_start_timestamp_seconds 0(\.0)?$/)

    state.update!(refused_total: 7, list_mail_log_since: Time.zone.at(1_700_000_000))
    get "/metrics"
    expect(response.body).to match(/^hackorum_list_mail_refused_messages\{mailbox="#{label}"\} 7(\.0)?$/)
    expect(response.body).to match(/^hackorum_list_mail_log_start_timestamp_seconds 1700000000(\.0)?$/)
  end

  it "counts CSP violation reports with allowlisted directive labels" do
    skip "run with METRICS_ENABLED=1 to exercise the exporter" unless Hackorum::Metrics.enabled?
    post "/csp-reports",
         params: { "csp-report" => { "effective-directive" => "script-src", "disposition" => "enforce" } }.to_json,
         headers: { "CONTENT_TYPE" => "application/csp-report" }
    expect(response).to have_http_status(:no_content)

    post "/csp-reports",
         params: { "csp-report" => { "effective-directive" => "navigate-to", "disposition" => "weird" } }.to_json,
         headers: { "CONTENT_TYPE" => "application/csp-report" }
    expect(response).to have_http_status(:no_content)

    get "/metrics"
    expect(response.body).to match(/^hackorum_csp_reports_total\{directive="script-src",disposition="enforce"\} [1-9]/)
    expect(response.body).to match(/^hackorum_csp_reports_total\{directive="other",disposition="other"\} [1-9]/)
  end
end
