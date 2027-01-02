require "rails_helper"

RSpec.describe "Web database budget", type: :request do
  self.use_transactional_tests = false
  let(:db) { ActiveRecord::Base.connection }

  it "stops repeated short calls even across a rescued error and restores the pool" do
    original = db.select_value("SHOW statement_timeout")
    stub_const("WebDatabaseBudget::TOTAL", 0.1)
    allow_any_instance_of(TopicsController).to receive(:index) do |controller|
      3.times { db.execute("SELECT pg_sleep(0.06)") }
      controller.render plain: "finished"
    rescue StandardError
      controller.render plain: "fallback"
    end
    get topics_path
    expect(response.status).to eq(503)
    expect(response.body).to include("too long")
    expect(db.select_value("SHOW statement_timeout")).to eq(original)
  end

  it "reports an anonymous token lookup timeout using the API contract" do
    allow(Api::RequestToken).to receive(:resolve) { db.execute("SELECT pg_sleep(0.1)") }
    stub_const("WebDatabaseBudget::STATEMENT", 0.03)
    get "/api/v1/topics"
    expect(response.status).to eq(400)
    expect(response.parsed_body.dig("error", "code")).to eq("query_too_expensive")
  end

  it "resumes the original allowance after an authorized change" do
    stub_const("WebDatabaseBudget::TOTAL", 0.18)
    app = WebDatabaseBudget.new(lambda do |_env|
      db.execute("SELECT pg_sleep(0.1)")
      WebDatabaseBudget.authorized { db.execute("SELECT pg_sleep(0.2)") }
      db.execute("SELECT pg_sleep(0.1)")
      [ 200, {}, [] ]
    end)
    status, headers, body = app.call(Rack::MockRequest.env_for("/notes", method: "POST"))
    expect(status).to eq(503)
    expect(headers["cache-control"]).to eq("no-store")
    expect(body.join).to include("may have taken effect")
    expect(WebDatabaseBudget.current).to be_nil
  end

  it "keeps a stricter database limit on anonymous API requests" do
    db.execute("SET statement_timeout = 30")
    allow_any_instance_of(Api::TopicList).to receive(:relation) do
      db.execute("SELECT pg_sleep(0.1)")
      Topic.none
    end
    get "/api/v1/topics"
    expect(response.status).to eq(400)
    expect(db.select_value("SHOW statement_timeout")).to eq("30ms")
  ensure
    db.execute("RESET statement_timeout")
  end

  it "uses action-specific advice before routing" do
    app = WebDatabaseBudget.new(->(_) { WebDatabaseBudget.current.expire! })
    expect(app.call(Rack::MockRequest.env_for("/auth/google_oauth2/callback")).last.join).to include("may have taken effect")
    expect(app.call(Rack::MockRequest.env_for("/topics/search")).last.join).to include("fewer terms")
  end

  it "logs the path and elapsed database time without query parameters" do
    app = WebDatabaseBudget.new(->(_) { WebDatabaseBudget.current.expire! })
    expect(Rails.logger).to receive(:warn).with(%r{\ADatabase limit timeout path="/topics/new_topics_count" used=0.0s\z})
    response = app.call(Rack::MockRequest.env_for("/topics/new_topics_count?viewing_since=123"))
    expect(response.last.join).to eq(WebDatabaseBudget::READ)
  end

  it "returns JSON for implicit JSON routes before dispatch" do
    app = WebDatabaseBudget.new(->(_) { WebDatabaseBudget.current.expire! })
    %w[/dashboard/bugs/groups /topics/1/summary].each do |url|
      response = app.call(Rack::MockRequest.env_for(url))
      expect(response[1]["content-type"]).to eq("application/json")
    end
  end

  it "keeps claim checks budgeted even when model writes are enabled" do
    app = WebDatabaseBudget.new(lambda do |_env|
      limit = WebDatabaseBudget.current
      limit.model_writes = true
      WebDatabaseBudget.write_scope do |authorized|
        expect(limit.model_writes).to be(false)
        expect(limit.paused).to be_falsey
        authorized.call
        expect(limit.paused).to be(true)
      end
      expect(limit.model_writes).to be(true)
      expect(limit.paused).to be_falsey
      [ 200, {}, [] ]
    end)
    app.call(Rack::MockRequest.env_for("/admin/users"))
  end

  it "does not retry a concurrent CSV cache fill" do
    app = WebDatabaseBudget.new(->(_) { raise WebDatabaseBudget::Busy })
    status, headers, body = app.call(Rack::MockRequest.env_for("/stats/people.csv"))
    expect(status).to eq(503)
    expect(headers["content-type"]).to start_with("text/plain")
    expect(headers["x-hackorum-limit"]).to eq("busy")
    expect(body.join).to include("being calculated")
  end

  it "stops before the caller can act on an over-budget result" do
    continued = false
    app = WebDatabaseBudget.new(lambda do |_env|
      limit = WebDatabaseBudget.current
      allow(limit).to receive(:now).and_return(100, 100, 109, 109)
      db.execute("SELECT 1")
      continued = true
      [ 200, {}, [] ]
    end)
    expect(app.call(Rack::MockRequest.env_for("/topics")).first).to eq(503)
    expect(continued).to be(false)
  end

  it "keeps translated prepare timeouts sticky" do
    app = WebDatabaseBudget.new(lambda do |_env|
      begin
        WebDatabaseBudget.current.measure(db.raw_connection, "SELECT 1") { raise ActiveRecord::QueryCanceled }
      rescue StandardError
        [ 200, {}, [] ]
      end
    end)
    expect(app.call(Rack::MockRequest.env_for("/topics")).first).to eq(503)
  end

  it "preserves verification headers" do
    allow(UserToken).to receive(:find_usable) { WebDatabaseBudget.current.expire! }
    %w[/verify /verify.html].each do |url|
      get url, params: { token: "abc" }
      expect(response.status).to eq(503)
      expect(response.headers["Referrer-Policy"]).to eq("no-referrer")
    end
  end

  it "stops on an existing timeout during authorized work" do
    db.execute("SET statement_timeout = 50")
    app = WebDatabaseBudget.new(lambda do |_|
      begin
        WebDatabaseBudget.authorized { db.execute("SELECT pg_sleep(0.12)") }
      rescue StandardError
        db.execute("SELECT 1")
      end
      [ 200, {}, [] ]
    end)
    expect(app.call(Rack::MockRequest.env_for("/notes", method: "POST")).first).to eq(503)
  ensure
    db.execute("RESET statement_timeout")
  end
end

RSpec.describe "Authorized note deletion", type: :request do
  let(:db) { ActiveRecord::Base.connection }

  it "finishes authorized note deletion" do
    note = create(:note)
    sign_in_as(note.author)
    stub_const("WebDatabaseBudget::STATEMENT", 0.05)
    db.execute("CREATE FUNCTION slow_note() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_sleep(0.12); RETURN NULL; END $$")
    db.execute("CREATE TRIGGER slow_delete AFTER DELETE ON note_tags FOR EACH STATEMENT EXECUTE FUNCTION slow_note()")
    delete note_path(note)
    expect(note.reload.deleted_at).to be_present
    expect(response.status).to eq(302)
  ensure
    db.execute("DROP FUNCTION IF EXISTS slow_note() CASCADE")
  end
end

RSpec.describe "Authorized changes", type: :request do
  it "finishes the team reservation release after destroy" do
    user = create(:user)
    team = create(:team)
    create(:team_member, team:, user:, role: :admin)
    sign_in_as(user)
    slow("name_reservations", "DELETE")
    delete settings_team_path(team)
    expect(response.status).to eq(302)
    expect(Team.exists?(team.id)).to be(false)
  end

  it "finishes reserving a username after save" do
    user = create(:user)
    sign_in_as(user)
    delay_check(User, :reserve_username)
    patch settings_username_path, params: { user: { username: "new_username" } }
    expect(response.status).to eq(302)
    expect(user.reload.username).to eq("new_username")
  end

  it "limits username validation before save" do
    user = create(:user)
    sign_in_as(user)
    delay_check(User, :valid?)
    patch settings_username_path, params: { user: { username: "new_username" } }
    expect(response.status).to eq(503)
    expect(user.reload.username).not_to eq("new_username")
  end

  it "limits the unused tag check before destroy" do
    sign_in_as(create(:user, admin: true))
    tag = create(:global_tag, name: "unused")
    delay_check(GlobalTag, :ensure_unused)
    delete admin_global_tag_path(tag)
    expect(response.status).to eq(503)
    expect(GlobalTag.exists?(tag.id)).to be(true)
  end

  it "limits the login address check before destroy" do
    sign_in_as(create(:user, admin: true))
    mailbox = Mailbox.grant!(user: create(:user), login: "testmail")
    address = mailbox.add_alias("testalias")
    delay_check(MailboxAddress, :protect_login)
    delete admin_mailbox_address_path(mailbox, address)
    expect(response.status).to eq(503)
    expect(MailboxAddress.exists?(address.id)).to be(true)
  end

  def delay_check(model, method)
    stub_const("WebDatabaseBudget::STATEMENT", 0.05)
    allow_any_instance_of(model).to receive(method).and_wrap_original do |original, *args|
      ActiveRecord::Base.connection.execute("SELECT pg_sleep(0.15)")
      original.call(*args)
    end
  end

  def slow(table, op = "UPDATE")
    stub_const("WebDatabaseBudget::STATEMENT", 0.05)
    db = ActiveRecord::Base.connection
    db.execute("CREATE FUNCTION slow_change() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_sleep(0.15); RETURN NULL; END $$")
    db.execute("CREATE TRIGGER slow AFTER #{op} ON #{table} FOR EACH STATEMENT EXECUTE FUNCTION slow_change()")
  end

  describe "sending with Google" do
    let(:user) { create(:user, person: create(:person)) }
    let(:sender) { create(:alias, user:, person: user.person, email: "me@example.com", verified_at: Time.current) }
    let!(:identity) do
      create(:identity, user:, email: sender.email, refresh_token: "old", access_token: "at", access_token_expires_at: 1.hour.from_now)
    end
    let(:draft) { create(:outgoing_draft, user:, identity:, sender_alias: sender) }

    before do
      create(:user_feature, user:, feature: "email_sending")
      sign_in_as(user)
      allow(Gmail::SendClient).to receive(:send_raw).and_return({ "id" => "g" })
      allow(OAuth::GoogleHttp).to receive(:post_form)
    end

    around { |example| with_env("HACKORUM_DEV_REPLY_TO" => "dev@example.net") { example.run } }

    def send_draft
      digest = Outgoing::RecipientResolver.for(draft.reload).digest
      post(send_now_draft_path(draft), params: { version: draft.version, recipients_digest: digest })
    end

    it "limits the check of the authorization" do
      delay_check(OutgoingDraft, :send_identity!)
      send_draft
      expect(response.status).to eq(503)
      expect(draft.reload).to be_idle
      expect(Gmail::SendClient).not_to have_received(:send_raw)
    end

    it "finishes the send after the check" do
      slow("outgoing_drafts")
      send_draft
      expect(response.status).to eq(302)
      expect(draft.reload).to be_sent
    end

    it "finishes revoking" do
      slow("identities")
      delete settings_send_auth_path(identity_id: identity.id)
      expect(response.status).to eq(302)
      expect(Identity.with_stored_tokens).to be_empty
    end

    it "finishes authorizing a login again" do
      mock_google_oauth(uid: identity.uid, email: sender.email,
                        credentials: { token: "new", refresh_token: "new", scope: OAuth::Scopes::SEND })
      slow("identities")
      post "/auth/google_oauth2?send=1"
      follow_redirect!
      expect(response.status).to eq(302)
      expect(identity.reload.refresh_token).to eq("new")
    end
  end

  describe "the access to an account" do
    let(:user) { create(:user, password: "oldsecret", password_confirmation: "oldsecret") }
    let!(:work) { create(:alias, user:, person: user.person, email: "work@example.com", verified_at: 1.day.ago) }
    let!(:identity) { create(:identity, user:, email: "work@example.com", refresh_token: "r") }

    before do
      create(:alias, user:, person: user.person, email: "me@example.com", verified_at: 2.days.ago)
      allow(OAuth::GoogleHttp).to receive(:post_form)
      sign_in_as(user)
    end

    {
      "removing an address" => -> { delete address_settings_email_path(work) },
      "disconnecting a login" => -> { delete settings_identity_path(identity) },
      "changing the password" => -> { patch settings_update_current_password_path, params: { password: "newsecret", password_confirmation: "newsecret" } },
      "signing out the others" => -> { delete settings_sessions_path }
    }.each do |name, request|
      it "finishes #{name}" do
        slow("users")
        instance_exec(&request)
        expect(response.status).to eq(302)
        expect(flash[:notice]).to be_present
      end
    end

    it "limits the check of an address" do
      delay_check(AddressRemoval, :check!)
      delete address_settings_email_path(work)
      expect(response.status).to eq(503)
      expect(work.reload.verified_at).to be_present
    end
  end

  describe "a password reset without a session" do
    let(:user) { create(:user, password: "oldsecret", password_confirmation: "oldsecret") }

    before { create(:alias, user:, person: user.person, email: "me@example.com", verified_at: 1.day.ago) }

    it "limits making a link" do
      slow("user_tokens", "INSERT")
      expect { post password_path, params: { email: "me@example.com" } }.not_to change { ActionMailer::Base.deliveries.size }
      expect(response.status).to eq(503)
      expect(UserToken.count).to eq(0)
    end

    it "limits deleting the link of a failed mail" do
      allow_any_instance_of(Mail::TestMailer).to receive(:deliver!).and_raise(Net::ReadTimeout)
      slow("user_tokens", "DELETE")
      post password_path, params: { email: "me@example.com" }
      expect(response.status).to eq(503)
    end

    it "limits the new password" do
      _, raw = UserToken.issue!(purpose: "reset_password", user:, email: "me@example.com")
      slow("users")
      patch password_path, params: { token: raw, password: "newsecret", password_confirmation: "newsecret" }
      expect(response.status).to eq(503)
      expect(user.reload.authenticate("oldsecret")).to be_truthy
    end
  end

  it "hides a review" do
    sign_in_as(create(:user, admin: true))
    review = create(:agentic_review)
    slow("agentic_reviews")
    post hide_agentic_review_path(review)
    expect(response.status).to eq(302)
  end

  it "recolors stored findings" do
    user = create(:user)
    create(:user_feature, user:, feature: "agentic_reviews")
    sign_in_as(user)
    reviewer = create(:agentic_reviewer, user:)
    create(:agentic_review_finding, agentic_review: create(:agentic_review, agentic_reviewer: reviewer))
    slow("agentic_review_findings")
    patch settings_agentic_reviewer_path(reviewer), params: { category_colors: [ { category: "bug", color: "orange" } ] }
    expect(response.status).to eq(302)
  end

  it "removes a confirmed bug link" do
    sign_in_as(create(:user))
    a, b = 2.times.map do
      topic = create(:topic)
      create(:bug_state, topic:, triage_run: create(:triage_run, topic:, verdict: "confirmed_bug"))
    end
    TriageLink.upsert_pair!(a.topic_id, b.topic_id, evidence: "human", source: "human")
    slow("triage_links", "DELETE")
    post unlink_topic_bug_review_path(a.topic), params: { lock_version: a.lock_version, other_topic_id: b.topic_id }
    expect(response.status).to eq(302)
  end

  it "deletes tree history before destroying a group" do
    sign_in_as(create(:user, admin: true))
    group = create(:feature_group)
    create(:wiki_edit, domain: "tree", feature_group: group, topic: nil, kind: "rename")
    slow("wiki_edits", "DELETE")
    delete admin_feature_group_path(group)
    expect(response.status).to eq(302)
  end

  it "refreshes versions after releasing a membership" do
    sign_in_as(create(:user, admin: true))
    group = create(:feature_group)
    topic = create(:topic)
    create(:feature_group_topic, feature_group: group, topic: topic)
    create(:feature_group_version, feature_group: group, source: "computed")
    slow("feature_group_versions", "DELETE")
    delete release_admin_feature_group_membership_path(topic.id)
    expect(response.status).to eq(302)
  end

  it "refreshes versions after classification" do
    Classify::Setup.call!
    sign_in_as(create(:user))
    group = create(:feature_group)
    topic = create(:topic)
    create(:feature_group_version, feature_group: group, source: "computed")
    slow("feature_group_versions", "DELETE")
    patch topic_classification_review_path(topic), params: {
      lock_version: "new",
      node: group.id,
      classification: { kind: "feature", size: "minor", enhancement: "0" }
    }
    expect(response.status).to eq(302)
  end

  it "drops a commit link" do
    sign_in_as(create(:user, admin: true))
    topic = create(:topic)
    commit = create(:commit)
    create(:commit_topic, topic: topic, commit: commit, source: "triage")
    slow("commit_topics", "DELETE")
    post commit_admin_triage_dismissals_path, params: { topic_id: topic.id, commit_id: commit.id }
    expect(response.status).to eq(302)
  end

  it "clears held runs" do
    Triage::Setup.call!
    sign_in_as(create(:user, admin: true))
    topic = create(:topic)
    run = create(:triage_run, topic: topic, held: "security", verdict: "confirmed_bug", repro_status: "reproduced", impact: "high", result: { "summary" => "x" })
    create(:triage_hold, topic: topic, triage_run: run, reason: "security")
    slow("triage_runs", "UPDATE")
    post clear_admin_triage_hold_path(topic.id)
    expect(response.status).to eq(302)
  end

  it "publishes links when releasing a hold" do
    Triage::Setup.call!
    sign_in_as(create(:user, admin: true))
    topic = create(:topic)
    commit = create(:commit)
    run = create(:triage_run, topic: topic, held: "security", verdict: "confirmed_bug", repro_status: "reproduced", impact: "high", result: { "summary" => "x" })
    create(:triage_commit, triage_run: run, commit: commit, role: "fix", found_by: "bisect")
    create(:triage_hold, topic: topic, triage_run: run, reason: "security")
    slow("topic_links", "DELETE")
    post release_admin_triage_hold_path(topic.id)
    expect(response.status).to eq(302)
  end

  it "counts invitations after checking team permissions" do
    admin = create(:user)
    invitee = create(:user, username: "invitee1", verified_at: Time.current)
    team = create(:team)
    create(:team_member, team: team, user: admin, role: :admin)
    sign_in_as(admin)
    slow("users", "UPDATE")
    post settings_team_invitations_path(team), params: { username: invitee.username }
    expect(response.status).to eq(302)
  end
end

RSpec.describe "Savepoint outer commit authorization", type: :request do
  self.use_transactional_tests = false

  after do
    FeatureGroup.where(name: "sp-test-group").delete_all
  end

  it "keeps the outer commit authorized after releasing a savepoint" do
    db = ActiveRecord::Base.connection
    outer_paused = :unset
    app = WebDatabaseBudget.new(lambda do |_env|
      WebDatabaseBudget.current.model_writes = true
      ActiveRecord::Base.transaction do
        ActiveRecord::Base.transaction(requires_new: true) do
          FeatureGroup.create!(name: "sp-test-group", source: "human")
        end
        db.current_transaction.after_commit do
          outer_paused = WebDatabaseBudget.current.paused
        end
      end
      [ 200, {}, [] ]
    end)
    expect(app.call(Rack::MockRequest.env_for("/notes", method: "POST")).first).to eq(200)
    expect(outer_paused).to be(true)
  end
end
