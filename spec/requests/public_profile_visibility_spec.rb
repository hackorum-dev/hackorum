require "rails_helper"

RSpec.describe "Public profile and address visibility", type: :request do
  let(:now) { Time.zone.parse("2026-11-06 12:00") }

  def make_account_only_user(username:, email:, alias_name: nil)
    person = create(:person)
    user = create(:user, person: person, username: username, verified_at: Time.current)
    al = create(:alias, user: user, person: person, name: alias_name || email, email: email,
                sender_count: 0, verified_at: Time.current)
    person.update!(default_alias_id: al.id)
    [ user, person, al ]
  end

  def auth_headers_for(user)
    _token, secret = ApiToken.issue!(user: user, name: "test-token")
    { "Authorization" => "Bearer #{secret}" }
  end

  describe "account-only user" do
    let!(:account_data) { make_account_only_user(username: "quietuser", email: "quiet.private@example.com") }
    let(:user) { account_data[0] }
    let(:person) { account_data[1] }
    let(:private_alias) { account_data[2] }

    it "returns 404 on web profiles, stats person pages, and API people endpoints" do
      travel_to(now) do
        build_stats_release_fixture

        [
          person_path(person.id),
          person_path(private_alias.email),
          person_commits_path(person.id),
          person_commits_path(private_alias.email),
          "/stats/releases/19/person/#{person.id}",
          "/stats/releases/19/person/#{private_alias.email}",
          "/api/v1/people/#{ERB::Util.url_encode(private_alias.email)}",
          "/api/v1/people/#{ERB::Util.url_encode(private_alias.email)}/topics",
          "/api/v1/people/#{ERB::Util.url_encode(private_alias.email)}/patchsets"
        ].each do |path|
          get path
          expect(response).to have_http_status(:not_found), "expected 404 for #{path}, got #{response.status}"
        end
      end
    end

    it "returns no match in web search and API author filters" do
      get search_topics_path, params: { q: "from:#{private_alias.email}" }
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("No matching email found")

      get search_topics_path, params: { q: "from:quiet.private" }
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("No matching author found")

      [
        "/api/v1/topics?author=#{ERB::Util.url_encode(private_alias.email)}",
        "/api/v1/events?author=#{ERB::Util.url_encode(private_alias.email)}",
        "/api/v1/branches?author=#{ERB::Util.url_encode(private_alias.email)}"
      ].each do |path|
        get path
        expect(response).to have_http_status(:ok)
        expect(JSON.parse(response.body)["data"]).to eq([])
      end
    end

    it "returns person: nil with emails preserved on /api/v1/me" do
      get "/api/v1/me", headers: auth_headers_for(user)
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body["person"]).to be_nil
      expect(body["emails"]).to eq([ "quiet.private@example.com" ])
    end

    it "links signed-in navbar (desktop and mobile) to settings_profile_path instead of a 404 profile" do
      sign_in_as(user)
      get topics_path
      expect(response).to have_http_status(:ok)

      doc = Nokogiri::HTML(response.body)
      nav_links = doc.css("a.nav-user")
      expect(nav_links.size).to eq(2)
      nav_links.each do |link|
        expect(link["href"]).to eq(settings_profile_path)
        expect(link.text.strip).to eq("quietuser")
      end
      expect(response.body).not_to include(private_alias.email)
    end

    it "renders plain-text username with no email, Gravatar, or /person link on team profiles and topic-list popovers" do
      public_person = create(:person)
      public_user = create(:user, person: public_person, username: "pubviewer", verified_at: Time.current)
      public_alias = create(:alias, :with_sent_messages, user: public_user, person: public_person,
                            name: "Public Viewer", email: "pubviewer@example.com", verified_at: Time.current)
      public_person.update!(default_alias_id: public_alias.id)

      team = create(:team, name: "privacy-team", visibility: :open)
      create(:team_member, team: team, user: public_user, role: :admin)
      create(:team_member, team: team, user: user, role: :member)

      topic = create(:topic, creator_alias: public_alias, title: "Team Visibility Thread")
      msg = create(:message, topic: topic, sender: public_alias)
      TopicStar.create!(user: user, topic: topic)
      MessageReadRange.create!(user: user, topic: topic, range_start_message_id: msg.id, range_end_message_id: msg.id, message_count: 1, read_at: Time.current)

      private_hash = Digest::MD5.hexdigest(private_alias.email.downcase)

      get team_profile_path(team.name)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("quietuser")
      expect(response.body).not_to include(private_alias.email)
      expect(response.body).not_to include(private_hash)
      expect(response.body).not_to include(person_path(person.id))
      expect(response.body).to include(person_path(public_alias.email))

      sign_in_as(public_user)
      get topics_path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("quietuser")
      expect(response.body).not_to include(private_alias.email)
      expect(response.body).not_to include(private_hash)
      expect(response.body).not_to include(person_path(person.id))
    end

    it "uses safe display_name_for_user on team settings and global notes for bare-email and named aliases" do
      named_user, _named_person, named_alias = make_account_only_user(
        username: "namedacct", email: "named.private@example.com", alias_name: "Named Account"
      )
      team = create(:team, name: "settings-team", visibility: :private)
      create(:team_member, team: team, user: user, role: :admin)
      create(:team_member, team: team, user: named_user, role: :member)

      pub_alias = create(:alias, :with_sent_messages, name: "Starter", email: "starter@example.com")
      topic = create(:topic, creator_alias: pub_alias)
      create(:message, topic: topic, sender: pub_alias)
      Note.create!(topic: topic, author: user, last_editor: user, body: "Global note from bare email user", global: true)
      Note.create!(topic: topic, author: named_user, last_editor: named_user, body: "Global note from named user", global: true)

      sign_in_as(user)
      get settings_team_path(team)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("quietuser")
      expect(response.body).to include("Named Account")
      expect(response.body).not_to include(private_alias.email)
      expect(response.body).not_to include(named_alias.email)

      get topic_path(topic)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("quietuser")
      expect(response.body).to include("Named Account")
      expect(response.body).not_to include(private_alias.email)
      expect(response.body).not_to include(named_alias.email)
    end

    it "shows privacy note on /settings/account and keeps admin pages showing emails without broken profile links" do
      admin_person = create(:person)
      admin_user = create(:user, person: admin_person, username: "siteadmin", admin: true, verified_at: Time.current)
      admin_alias = create(:alias, :with_sent_messages, user: admin_user, person: admin_person,
                           name: "Site Admin", email: "admin@example.com", verified_at: Time.current)
      admin_person.update!(default_alias_id: admin_alias.id)

      sign_in_as(user)
      get settings_account_path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("never shown publicly")

      sign_in_as(admin_user)
      get admin_users_path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(private_alias.email)
      expect(response.body).not_to include(person_path(private_alias.email))
      expect(response.body).not_to include(person_path(person.id))
      expect(response.body).to include(person_path(admin_alias.email))

      get admin_people_path(q: private_alias.email)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(private_alias.email)
      expect(response.body).not_to include(person_path(private_alias.email))
      expect(response.body).not_to include(person_path(person.id))
    end
  end

  describe "public person with an account-only primary alias" do
    let!(:person) { create(:person) }
    let!(:user) { create(:user, person: person, username: "patposter", verified_at: Time.current) }
    let!(:posted_alias) do
      create(:alias, :with_sent_messages, user: user, person: person,
             name: "Pat Archive", email: "pat.archive@example.com", created_at: 2.years.ago)
    end
    let!(:private_primary) do
      create(:alias, user: user, person: person,
             name: "Pat Poster", email: "pat.secret.local@corp.example",
             sender_count: 0, verified_at: Time.current, created_at: 1.day.ago)
    end
    let!(:private_secondary) do
      create(:alias, user: user, person: person,
             name: "Pat Secondary", email: "pat.second.secret@corp.example",
             sender_count: 0, verified_at: Time.current, created_at: 1.hour.ago)
    end
    let!(:topic) { create(:topic, creator_alias: posted_alias, title: "Pat Public Thread") }
    let!(:message) { create(:message, topic: topic, sender: posted_alias, body: "Hello hackers") }

    before do
      person.update!(default_alias_id: private_primary.id)
    end

    it "keeps real display name and primary Gravatar while never displaying or linking account-only emails" do
      primary_hash = Digest::MD5.hexdigest(private_primary.email.downcase)

      get person_path(posted_alias.email)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Pat Poster")
      expect(response.body).to include(primary_hash)
      expect(response.body).to include(posted_alias.email)
      expect(response.body).not_to include(private_primary.email)
      expect(response.body).not_to include(private_secondary.email)
      expect(response.body).not_to include("pat.secret.local")
      expect(response.body).not_to include("pat.second.secret")

      doc = Nokogiri::HTML(response.body)
      doc.css("a[href]").each do |link|
        expect(link["href"]).not_to include(private_primary.email)
        expect(link["href"]).not_to include("pat.secret.local")
        expect(link["href"]).not_to include(private_secondary.email)
      end

      get topic_path(topic)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Pat Poster")
      expect(response.body).to include(posted_alias.email)
      expect(response.body).not_to include(private_primary.email)
      expect(response.body).not_to include(private_secondary.email)

      get "/api/v1/people/#{ERB::Util.url_encode(posted_alias.email)}"
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body["name"]).to eq("Pat Poster")
      expect(body["email"]).to eq(posted_alias.email)
      expect(body["html_url"]).to end_with(person_path(posted_alias.email))
      expect(body["aliases"].map { |a| a["email"] }).to eq([ posted_alias.email ])
      expect(response.body).not_to include(private_primary.email)
      expect(response.body).not_to include(private_secondary.email)
    end

    it "never embeds an account-only email in outgoing reply quotes" do
      replier_person = create(:person)
      replier = create(:user, person: replier_person, username: "replier", verified_at: Time.current)
      replier_alias = create(:alias, :with_sent_messages, user: replier, person: replier_person,
                             name: "Replier", email: "replier@example.com", verified_at: Time.current)
      replier_person.update!(default_alias_id: replier_alias.id)
      UserFeature.create!(user: replier, feature: "email_sending")
      create(:identity, user: replier, provider: "google_oauth2", email: replier_alias.email,
             send_authorized_at: Time.current, access_token: "tok", refresh_token: "ref",
             scopes: OAuth::Scopes::GMAIL_SEND)

      result = Drafts::Creator.call(user: replier, reply_to_message: message.reload, quote: "Hello hackers")
      expect(result.draft.body).to include("Pat Poster <#{posted_alias.email}> wrote:")
      expect(result.draft.body).not_to include(private_primary.email)
    end

    it "returns 404 or no match for account-only primary and secondary emails and local parts, while matching real display name" do
      travel_to(now) do
        build_stats_release_fixture

        [ private_primary.email, private_secondary.email ].each do |secret_email|
          [
            person_path(secret_email),
            "/stats/releases/19/person/#{secret_email}",
            "/api/v1/people/#{ERB::Util.url_encode(secret_email)}"
          ].each do |path|
            get path
            expect(response).to have_http_status(:not_found), "expected 404 for #{path}"
          end

          get search_topics_path, params: { q: "from:#{secret_email}" }
          expect(response.body).to include("No matching email found")
          expect(response.body).not_to include("Pat Public Thread")

          [
            "/api/v1/topics?author=#{ERB::Util.url_encode(secret_email)}",
            "/api/v1/events?author=#{ERB::Util.url_encode(secret_email)}",
            "/api/v1/branches?author=#{ERB::Util.url_encode(secret_email)}"
          ].each do |path|
            get path
            expect(JSON.parse(response.body)["data"]).to eq([])
          end
        end
      end

      get search_topics_path, params: { q: "from:pat.secret.local" }
      expect(response.body).not_to include("Pat Public Thread")
      expect(response.body).to include("No matching author found")

      get search_topics_path, params: { q: 'from:"Pat Poster"' }
      expect(response.body).to include("Pat Public Thread")
    end

    it "handles name-only git credit person with account-only primary alias cleanly on numeric profile routes" do
      git_person = create(:person)
      git_user = create(:user, person: git_person, username: "gitonly", verified_at: Time.current)
      git_private = create(:alias, user: git_user, person: git_person,
                           name: "Git Author", email: "git.private@corp.example",
                           sender_count: 0, verified_at: Time.current)
      git_person.update!(default_alias_id: git_private.id)
      commit = create(:commit, subject: "Git credited commit", committed_at: 2.days.ago)
      CommitPerson.create!(commit: commit, person: git_person, role: "author", raw_name: "Git Author", source: "parsed")

      get person_path(git_private.email)
      expect(response).to have_http_status(:not_found)

      get person_path(git_person.id)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Git Author")
      expect(response.body).not_to include(git_private.email)
      expect(response.body).not_to include("profile-email")

      doc = Nokogiri::HTML(response.body)
      doc.css("a[href]").each do |link|
        expect(link["href"]).not_to include("git.private")
      end

      get "/api/v1/me", headers: auth_headers_for(git_user)
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body["person"]).to include("id" => git_person.id, "name" => "Git Author", "email" => nil, "url" => nil)
      expect(body["person"]["html_url"]).to end_with(person_path(git_person.id))
    end
  end

  describe "additional aliases with multiple posted names on the same address" do
    it "keeps alternate posted names on the primary address listed under Additional aliases" do
      person = create(:person)
      primary = create(:alias, :with_sent_messages, person: person, name: "Jane Main", email: "jane@example.com", created_at: 2.years.ago)
      second_name = create(:alias, :with_sent_messages, person: person, name: "Jane Alternate", email: "jane@example.com", created_at: 1.year.ago)
      person.update!(default_alias_id: primary.id)

      get person_path(primary.email)
      expect(response).to have_http_status(:ok)
      doc = Nokogiri::HTML(response.body)
      additional = doc.css(".alias-list .alias-row-name").map(&:text)
      expect(additional).to include(second_name.name)
      expect(additional).not_to include(primary.name)
    end
  end

  describe "credited-only, contributor, and mention-only people with default_alias_id: nil" do
    it "renders 200 OK without crashing, including no-alias public people on numeric routes" do
      travel_to(now) do
        build_stats_release_fixture

        # Credited-only with no alias at all
        no_alias_person = create(:person, default_alias_id: nil)
        commit = create(:commit, subject: "No alias commit", committed_at: 1.month.ago)
        CommitPerson.create!(commit: commit, person: no_alias_person, role: "author", raw_name: "No Alias", source: "parsed")

        get person_path(no_alias_person.id)
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Unknown")
        expect(response.body).not_to include("profile-avatar-image")

        get "/stats/releases/19/person/#{no_alias_person.id}"
        expect(response).to have_http_status(:ok)

        # Contributor with publicly used alias and default_alias_id: nil
        contrib_person = create(:person, default_alias_id: nil)
        contrib_alias = create(:alias, person: contrib_person, name: "Contrib Person", email: "contrib@example.com", sender_count: 0)
        contrib_person.update_columns(default_alias_id: nil)
        ContributorMembership.create!(person: contrib_person, contributor_type: "major_contributor", email: contrib_alias.email)

        get person_path(contrib_alias.email)
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Contrib Person")
        expect(response.body).to include(contrib_alias.email)

        # Mention-only with default_alias_id: nil
        mention_person = create(:person, default_alias_id: nil)
        mention_alias = create(:alias, person: mention_person, name: "Mentioned Dev", email: "mentioned@example.com", sender_count: 0)
        mention_person.update_columns(default_alias_id: nil)
        Mention.create!(message: create(:message, trusted_author: true), alias: mention_alias, person: mention_person)

        get person_path(mention_alias.email)
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Mentioned Dev")
        expect(response.body).to include(mention_alias.email)

        get "/stats/releases/19/person/#{mention_alias.email}"
        expect(response).to have_http_status(:ok)
      end
    end

    it "uses consistent best-public avatar and email across topic, topic list, timeline, and team views when default_alias is nil" do
      person = create(:person)
      first = create(:alias, person: person, name: "Original", email: "first@example.org", created_at: 5.years.ago)
      create(:mention, alias: first, person: person, message: create(:message, trusted_author: true))
      later = create(:alias, :with_sent_messages, person: person, name: "Later", email: "later@example.org", created_at: 1.year.ago)
      topic = create(:topic, creator_alias: later, title: "Nil Default Avatar Topic")
      msg = create(:message, topic: topic, sender: later, trusted_author: true)
      topic.update_columns(last_sender_person_id: person.id)
      person.update_columns(default_alias_id: nil)

      get topic_path(topic)
      expect(response).to have_http_status(:ok)
      card = Nokogiri::HTML(response.body).at_css("#message-#{msg.id} .author-row")
      expect(card.at_css(".author-name a")["href"]).to eq(person_path(first.email))
      expect(card.at_css("img")["src"]).to eq(first.gravatar_url(size: 42))
      expect(card.at_css(".author-email").text).to eq(first.email)

      get topics_path
      expect(response).to have_http_status(:ok)
      byline_avatars = Nokogiri::HTML(response.body).css("#topic_#{topic.id} .topic-byline-avatar").map { |i| i["src"] }
      expect(byline_avatars).to eq([ first.gravatar_url(size: 20), first.gravatar_url(size: 20) ])

      get timeline_topic_path(topic)
      expect(response).to have_http_status(:ok)
      timeline_avatars = Nokogiri::HTML(response.body).css(".timeline-avatar").map { |i| i["src"] }
      expect(timeline_avatars).to eq([ first.gravatar_url(size: 40) ])

      user = create(:user, person: person, username: "nildefuser", verified_at: Time.current)
      team = create(:team, name: "nildef-team", visibility: :open)
      create(:team_member, team: team, user: user, role: :admin)

      get team_profile_path(team.name)
      expect(response).to have_http_status(:ok)
      doc = Nokogiri::HTML(response.body)
      expect(doc.at_css(".member-row-avatar")["src"]).to eq(first.gravatar_url(size: 32))
      expect(doc.at_css(".activity-sender-avatar")["src"]).to eq(first.gravatar_url(size: 32))
    end
  end

  describe "archive claiming paths keep account-only primary email hidden" do
    def assert_private_primary_hidden!(person:, private_alias:, archive_alias:)
      expect(person.reload.default_alias_id).to eq(private_alias.id)
      expect(person.public_profile?).to be(true)
      expect(person.display_name).to eq(private_alias.name)
      expect(person.public_email).to eq(archive_alias.email)
      expect(Person.find_public_by_email(private_alias.email)).to be_nil

      get person_path(private_alias.email)
      expect(response).to have_http_status(:not_found)

      get person_path(archive_alias.email)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(private_alias.name)
      expect(response.body).to include(archive_alias.email)
      expect(response.body).not_to include(private_alias.email)
    end

    it "hides private primary after self-service add_alias verification" do
      user, person, private_alias = make_account_only_user(
        username: "addaliasuser", email: "add.private@corp.example", alias_name: "Add Alias Real"
      )
      archive_person = create(:person)
      archive_alias = create(:alias, :with_sent_messages, person: archive_person,
                             name: "Add Archive", email: "add.archive@example.com")

      sign_in_as(user)
      _token, raw = UserToken.issue!(purpose: "add_alias", user: user, email: archive_alias.email, ttl: 1.hour)
      post verification_path, params: { token: raw }
      expect(response).to redirect_to(settings_account_path)

      assert_private_primary_hidden!(person: person, private_alias: private_alias, archive_alias: archive_alias)
    end

    it "hides private primary after Google account linking claims an archive person" do
      user, person, private_alias = make_account_only_user(
        username: "googlelinkuser", email: "glink.private@corp.example", alias_name: "Google Link Real"
      )
      archive_person = create(:person)
      archive_alias = create(:alias, :with_sent_messages, person: archive_person,
                             name: "Google Archive", email: "glink.archive@example.com")

      sign_in_as(user)
      mock_google_oauth(uid: "uid-glink-1", email: archive_alias.email, name: "Google Link Name")
      post "/auth/google_oauth2?link=1"
      follow_redirect!
      expect(response).to redirect_to(settings_account_path)

      assert_private_primary_hidden!(person: person, private_alias: private_alias, archive_alias: archive_alias)
    end

    it "hides private primary after admin add_email claims an archive person" do
      admin = create(:user, admin: true, username: "emailadmin", verified_at: Time.current)
      user, person, private_alias = make_account_only_user(
        username: "adminadduser", email: "admadd.private@corp.example", alias_name: "Admin Add Real"
      )
      archive_person = create(:person)
      archive_alias = create(:alias, :with_sent_messages, person: archive_person,
                             name: "Admin Archive", email: "admadd.archive@example.com")

      sign_in_as(admin)
      post add_email_admin_user_path(user), params: { email: archive_alias.email }
      expect(response).to redirect_to(admin_users_path)

      assert_private_primary_hidden!(person: person, private_alias: private_alias, archive_alias: archive_alias)
    end

    it "hides private primary after PersonMergeService merges an archive person into the account" do
      admin = create(:user, admin: true, username: "mergeadmin", verified_at: Time.current)
      _user, person, private_alias = make_account_only_user(
        username: "mergeacct", email: "merge.private@corp.example", alias_name: "Merge Real"
      )
      archive_person = create(:person)
      archive_alias = create(:alias, :with_sent_messages, person: archive_person,
                             name: "merge.archive@example.com", email: "merge.archive@example.com")

      result = PersonMergeService.new(source_person: archive_person, target_person: person, merged_by: admin).call
      expect(result).to be_success

      assert_private_primary_hidden!(person: person, private_alias: private_alias, archive_alias: archive_alias)
    end
  end

  describe "rendered query-count regressions" do
    def count_visibility_queries(&block)
      count = 0
      cb = lambda do |*, payload|
        next if payload[:name] == "SCHEMA" || payload[:cached]
        sql = payload[:sql].to_s
        count += 1 if sql.include?("commit_people") || sql.include?("contributor_memberships")
      end
      ActiveSupport::Notifications.subscribed(cb, "sql.active_record", &block)
      count
    end

    it "batches visibility queries on GET /topics as rows grow" do
      add_row = lambda do |i|
        u = create(:user, username: "topicvis#{i}", verified_at: Time.current)
        priv = create(:alias, user: u, person: u.person, name: "hidden#{i}@corp.example", email: "hidden#{i}@corp.example", sender_count: 0)
        pub = create(:alias, :with_sent_messages, user: u, person: u.person, name: "Archive #{i}", email: "archive#{i}@example.com")
        u.person.update!(default_alias: priv)
        t = create(:topic, creator_alias: pub)
        create(:message, topic: t, sender: pub, trusted_author: true)
        t.update_columns(last_sender_person_id: u.person_id)
      end

      add_row.call(1)
      get topics_path
      q1 = count_visibility_queries { get topics_path }
      expect(response).to have_http_status(:ok)

      9.times { |i| add_row.call(i + 2) }
      q10 = count_visibility_queries { get topics_path }
      expect(response).to have_http_status(:ok)
      expect(q10).to eq(q1)
    end

    it "batches visibility queries on GET /topics/:id for inline messages and global notes" do
      starter = create(:alias, :with_sent_messages, name: "Thread Starter", email: "starter.q@example.com")
      topic = create(:topic, creator_alias: starter)
      create(:message, topic: topic, sender: starter, trusted_author: true)

      add_author_and_note = lambda do |i|
        u = create(:user, username: "showvis#{i}", verified_at: Time.current)
        priv = create(:alias, user: u, person: u.person, name: "showpriv#{i}@corp.example", email: "showpriv#{i}@corp.example", sender_count: 0)
        pub = create(:alias, :with_sent_messages, user: u, person: u.person, name: "Show Pub #{i}", email: "showpub#{i}@example.com")
        u.person.update!(default_alias: priv)
        create(:message, topic: topic, sender: pub, trusted_author: true)
        Note.create!(topic: topic, author: u, last_editor: u, body: "Global note #{i}", global: true)
      end

      add_author_and_note.call(1)
      q1 = count_visibility_queries { get topic_path(topic) }
      expect(response).to have_http_status(:ok)

      9.times { |i| add_author_and_note.call(i + 2) }
      q10 = count_visibility_queries { get topic_path(topic) }
      expect(response).to have_http_status(:ok)
      expect(q10).to eq(q1)
    end

    it "batches visibility queries on GET /settings/teams/:id as members grow" do
      admin, _, _ = make_account_only_user(username: "teamqadmin", email: "teamqadmin@corp.example")
      team = create(:team, name: "query-settings-team", visibility: :private)
      create(:team_member, team: team, user: admin, role: :admin)
      sign_in_as(admin)

      add_member = lambda do |i|
        u, _, _ = make_account_only_user(username: "teamqmem#{i}", email: "teamqmem#{i}@corp.example")
        create(:team_member, team: team, user: u, role: :member)
      end

      add_member.call(1)
      q1 = count_visibility_queries { get settings_team_path(team) }
      expect(response).to have_http_status(:ok)

      9.times { |i| add_member.call(i + 2) }
      q10 = count_visibility_queries { get settings_team_path(team) }
      expect(response).to have_http_status(:ok)
      expect(q10).to eq(q1)
    end
  end
end
