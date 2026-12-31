# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Guarded archive person claiming", type: :request do
  before { ActionMailer::Base.deliveries.clear }

  def add_sent_message(topic, sender_alias, created_at:, updated_at: created_at, trusted_author: true)
    msg = create(
      :message,
      topic: topic,
      sender_alias: sender_alias,
      created_at: created_at,
      updated_at: updated_at,
      trusted_author: trusted_author,
      state: Message::STATE_SENT
    )
    msg.update_columns(created_at: created_at, updated_at: updated_at, trusted_author: trusted_author)
    msg
  end

  def sign_in(email:, password: "secret")
    post session_path, params: { email: email, password: password }
    expect(response).to redirect_to(root_path)
  end

  def attach_verified_alias(user, email:, name: "Verified Name")
    al = create(:alias, user: user, person: user.person, email: email, name: name, verified_at: Time.current)
    user.person.update!(default_alias_id: al.id) if user.person&.default_alias_id.nil?
    al
  end

  describe "registration flow (POST /registration, GET /verify, POST /verify)" do
    it "keeps POST /registration neutral for guarded archive emails" do
      person = create(:person)
      create(:alias, person: person, email: "old-committer@example.com", name: "Old Committer")
      ContributorMembership.create!(person: person, contributor_type: "committer")

      expect {
        post registration_path, params: { email: "old-committer@example.com" }
      }.to change(UserToken, :count).by(1)

      expect(response).to redirect_to(root_path)
      expect(flash[:notice]).to eq(RegistrationsController::NEUTRAL_NOTICE)
      expect(ActionMailer::Base.deliveries.size).to eq(1)
    end

    it "refuses guarded archive person on GET and POST /verify without consuming token, preserving security headers" do
      person = create(:person)
      create(:alias, person: person, email: "stale-contrib@example.com", name: "Stale Contrib")
      ContributorMembership.create!(person: person, contributor_type: "core_team")

      token, raw = UserToken.issue!(purpose: "register", email: "stale-contrib@example.com", ttl: 24.hours)

      get verification_path(token: raw)
      follow_redirect!
      expect(response).to redirect_to(new_registration_path)
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(response.headers["Referrer-Policy"]).to eq("same-origin")
      expect(flash[:alert]).to eq(ArchivePersonClaim::GUARDED_SIGNUP_ALERT)
      expect(session[:pending_verification_token]).to be_nil
      expect(token.reload).not_to be_consumed

      expect {
        post verification_path, params: {
          token: raw,
          username: "attacker_reg",
          password: "secret123",
          password_confirmation: "secret123"
        }
      }.not_to change(User, :count)

      expect(response).to redirect_to(new_registration_path)
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(response.headers["Referrer-Policy"]).to eq("same-origin")
      expect(flash[:alert]).to eq(ArchivePersonClaim::GUARDED_SIGNUP_ALERT)
      expect(token.reload).not_to be_consumed
    end

    it "handles a guarded archive address containing '?' on GET /verify without error" do
      person = create(:person)
      al = create(:alias, person: person, email: "wo?rk@example.com", name: "Question Mark")
      create(:alias, person: person, email: "other-qm@example.com", name: "Other QM")
      topic = create(:topic, creator_alias: al)
      add_sent_message(topic, al, created_at: 10.months.ago)

      _token, raw = UserToken.issue!(purpose: "register", email: "wo?rk@example.com", ttl: 1.hour)

      get verification_path(token: raw)
      follow_redirect!
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("wo?rk@example.com")
    end

    it "adopts lowest-id Person, absorbs other matching archive Persons, preserves default_alias_id, and leaves sibling emails unverified" do
      p1 = create(:person)
      a1_default = create(:alias, person: p1, email: "sibling@example.com", name: "Primary Sibling")
      p1.update!(default_alias_id: a1_default.id)
      a1_claimed = create(:alias, person: p1, email: "multi-reg@example.com", name: "Multi One")
      ContributorMembership.create!(person: p1, contributor_type: "committer")

      p2 = create(:person)
      a2_claimed = create(:alias, person: p2, email: "multi-reg@example.com", name: "Multi Two")
      a2_extra = create(:alias, person: p2, email: "p2-extra@example.com", name: "P2 Extra")

      topic = create(:topic, creator_alias: a1_claimed)
      add_sent_message(topic, a1_claimed, created_at: 10.months.ago)
      add_sent_message(topic, a2_claimed, created_at: 10.months.ago)

      token, raw = UserToken.issue!(purpose: "register", email: "multi-reg@example.com", ttl: 24.hours)

      post verification_path, params: {
        token: raw,
        username: "multi_reg_user",
        password: "secret123",
        password_confirmation: "secret123"
      }

      expect(response).to redirect_to(new_session_path)
      user = User.find_by!(username: "multi_reg_user")
      expect(user.person_id).to eq(p1.id)
      expect(Person.find_by(id: p2.id)).to be_nil
      expect(p1.reload.default_alias_id).to eq(a1_default.id)

      expect(a1_claimed.reload.user_id).to eq(user.id)
      expect(a1_claimed.verified_at).to be_present
      expect(a2_claimed.reload.person_id).to eq(p1.id)
      expect(a2_claimed.user_id).to eq(user.id)
      expect(a2_claimed.verified_at).to be_present

      expect(a1_default.reload.user_id).to be_nil
      expect(a1_default.verified_at).to be_nil
      expect(a2_extra.reload.person_id).to eq(p1.id)
      expect(a2_extra.user_id).to be_nil
      expect(a2_extra.verified_at).to be_nil
      expect(Alias.claimed_by_other?("p2-extra@example.com", nil)).to be(true)
      expect(token.reload).to be_consumed
    end

    it "leaves a legacy unverified no-alias User intact on GET /verify and cleans it up on POST /verify" do
      person = create(:person)
      create(:alias, person: person, email: "legacy-get@example.com", name: "Legacy Get")
      legacy_user = create(:user, person: person, username: "legacy_unverified", verified_at: nil, deleted_at: nil)
      legacy_tok, = UserToken.issue!(purpose: "register", user: legacy_user, email: "legacy-get@example.com", ttl: 24.hours)

      token, raw = UserToken.issue!(purpose: "register", email: "legacy-get@example.com", ttl: 24.hours)

      # Read-only GET /verify must not destroy legacy_user
      get verification_path(token: raw)
      follow_redirect!
      expect(response).to have_http_status(:ok)
      expect(User.exists?(legacy_user.id)).to be(true)
      expect(UserToken.exists?(legacy_tok.id)).to be(true)

      # Locked POST /verify cleans up legacy_user and adopts person
      post verification_path, params: {
        token: raw,
        username: "fresh_owner",
        password: "secret123",
        password_confirmation: "secret123"
      }
      expect(response).to redirect_to(new_session_path)
      expect(User.exists?(legacy_user.id)).to be(false)
      expect(User.find_by!(username: "fresh_owner").person_id).to eq(person.id)
      expect(token.reload).to be_consumed
    end

    it "refuses cleanly without 500 when an archive Person has a deleted User or FK-blocked legacy User" do
      # Case 1: deleted User blocked on GET and POST
      p_del = create(:person)
      create(:alias, person: p_del, email: "deleted-ref@example.com", name: "Deleted Ref")
      create(:user, person: p_del, verified_at: Time.current, deleted_at: 1.day.ago)
      tok_del, raw_del = UserToken.issue!(purpose: "register", email: "deleted-ref@example.com", ttl: 24.hours)

      get verification_path(token: raw_del)
      follow_redirect!
      expect(response).to redirect_to(new_registration_path)
      expect(flash[:alert]).to eq(ArchivePersonClaim::INACTIVE_USER_CONFLICT_ALERT)
      expect(tok_del.reload).not_to be_consumed

      # Case 2: unverified User with FK child (note) + sibling Person with cleanable legacy user
      p1 = create(:person)
      create(:alias, person: p1, email: "fk-blocked@example.com", name: "FK One")
      cleanable_legacy = create(:user, person: p1, verified_at: nil, deleted_at: nil)

      p2 = create(:person)
      al2 = create(:alias, person: p2, email: "fk-blocked@example.com", name: "FK Two")
      fk_legacy = create(:user, person: p2, verified_at: nil, deleted_at: nil)
      topic = create(:topic, creator_alias: al2)
      create(:note, topic: topic, author: fk_legacy, body: "holds FK")

      tok_fk, raw_fk = UserToken.issue!(purpose: "register", email: "fk-blocked@example.com", ttl: 24.hours)

      # GET allows through (no deleted_at, no aliases), leaving both legacy users untouched
      get verification_path(token: raw_fk)
      follow_redirect!
      expect(response).to have_http_status(:ok)
      expect(User.exists?(cleanable_legacy.id)).to be(true)
      expect(User.exists?(fk_legacy.id)).to be(true)

      # POST rolls back cleanly (leaving both legacy users and token untouched), redirects without 500
      post verification_path, params: {
        token: raw_fk,
        username: "fk_claimer",
        password: "secret123",
        password_confirmation: "secret123"
      }
      expect(response).to redirect_to(new_registration_path)
      expect(flash[:alert]).to eq(ArchivePersonClaim::INACTIVE_USER_CONFLICT_ALERT)
      expect(User.exists?(cleanable_legacy.id)).to be(true)
      expect(User.exists?(fk_legacy.id)).to be(true)
      expect(tok_fk.reload).not_to be_consumed
    end
  end

  describe "Google signup, linking, and sending" do
    it "refuses Google signup for an inactive guarded archive Person without creating records or consuming tokens" do
      person = create(:person)
      create(:alias, person: person, email: "g-guarded@example.com", name: "G Guarded")
      ContributorMembership.create!(person: person, contributor_type: "committer")
      reg_tok, = UserToken.issue!(purpose: "register", email: "g-guarded@example.com", ttl: 24.hours)

      mock_google_oauth(uid: "uid-g-guarded", email: "g-guarded@example.com")
      expect {
        post "/auth/google_oauth2"
        follow_redirect!
      }.not_to change { [ User.count, Identity.count ] }

      expect(response).to redirect_to(new_session_path)
      expect(flash[:alert]).to eq(ArchivePersonClaim::GUARDED_SIGNUP_ALERT)
      expect(reg_tok.reload).not_to be_consumed
    end

    it "absorbs multiple archive Persons on eligible Google signup" do
      p1 = create(:person)
      a1 = create(:alias, person: p1, email: "g-multi@example.com", name: "G Multi 1")
      create(:alias, person: p1, email: "g-multi-alt@example.com", name: "G Multi Alt")
      p2 = create(:person)
      a2 = create(:alias, person: p2, email: "g-multi@example.com", name: "G Multi 2")

      topic = create(:topic, creator_alias: a1)
      add_sent_message(topic, a1, created_at: 10.months.ago)

      mock_google_oauth(uid: "uid-g-multi", email: "g-multi@example.com")
      post "/auth/google_oauth2"
      follow_redirect!

      expect(response).to redirect_to(root_path)
      identity = Identity.find_by!(uid: "uid-g-multi")
      expect(identity.user.person_id).to eq(p1.id)
      expect(Person.find_by(id: p2.id)).to be_nil
      expect(a1.reload.user_id).to eq(identity.user_id)
      expect(a2.reload.person_id).to eq(p1.id)
      expect(a2.user_id).to eq(identity.user_id)
    end

    it "applies guarded-person check and whole-person absorption on Google linking and sending" do
      user = create(:user, password: "secret", password_confirmation: "secret")
      attach_verified_alias(user, email: "linker@example.com")
      create(:user_feature, user: user, feature: "email_sending")
      sign_in(email: "linker@example.com")

      # Refused guarded archive Person on linking and sending
      guarded = create(:person)
      create(:alias, person: guarded, email: "g-link-guarded@example.com", name: "Guarded Link")
      ContributorMembership.create!(person: guarded, contributor_type: "major_contributor")
      tok, = UserToken.issue!(purpose: "register", email: "g-link-guarded@example.com", ttl: 24.hours)

      grant = { token: "a", refresh_token: "r", scope: OAuth::Scopes::SEND }
      mock_google_oauth(uid: "uid-link-refused", email: "g-link-guarded@example.com", credentials: grant)
      expect {
        post "/auth/google_oauth2?link=1"
        follow_redirect!
      }.not_to change(Identity, :count)
      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to eq(ArchivePersonClaim::GUARDED_LINK_ALERT)
      expect(tok.reload).not_to be_consumed

      expect {
        post "/auth/google_oauth2?send=1"
        follow_redirect!
      }.not_to change(Identity, :count)
      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to eq(ArchivePersonClaim::GUARDED_LINK_ALERT)
      expect(tok.reload).not_to be_consumed

      # Eligible guarded archive Person absorbed cleanly on linking
      eligible = create(:person)
      el_alias = create(:alias, person: eligible, email: "g-link-ok@example.com", name: "Eligible Link")
      el_other = create(:alias, person: eligible, email: "g-link-sibling@example.com", name: "Eligible Sibling")
      ContributorMembership.create!(person: eligible, contributor_type: "committer")
      topic = create(:topic, creator_alias: el_alias)
      add_sent_message(topic, el_alias, created_at: 10.months.ago)

      mock_google_oauth(uid: "uid-link-ok", email: "g-link-ok@example.com")
      expect {
        post "/auth/google_oauth2?link=1"
        follow_redirect!
      }.to change(Identity, :count).by(1)

      expect(response).to redirect_to(settings_account_path)
      expect(Person.find_by(id: eligible.id)).to be_nil
      expect(el_alias.reload.person_id).to eq(user.person_id)
      expect(el_alias.user_id).to eq(user.id)
      expect(el_other.reload.person_id).to eq(user.person_id)
      expect(el_other.user_id).to be_nil
      expect(user.person.reload.committer?).to be(true)
    end
  end

  describe "add_alias flow (POST /settings/emails, GET /verify, POST /verify)" do
    let!(:user) { create(:user, username: "adder", password: "secret", password_confirmation: "secret") }

    before do
      attach_verified_alias(user, email: "adder@example.com")
      sign_in(email: "adder@example.com")
    end

    it "refuses guarded archive person on POST /settings/emails without issuing a token or sending mail" do
      guarded = create(:person)
      create(:alias, person: guarded, email: "guarded-add@example.com", name: "Guarded Add")
      create(:alias, person: guarded, email: "guarded-add-2@example.com", name: "Guarded Add 2")

      expect {
        post settings_emails_path, params: { email: "guarded-add@example.com" }
      }.not_to change(UserToken, :count)

      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to eq(ArchivePersonClaim::GUARDED_LINK_ALERT)
      expect(ActionMailer::Base.deliveries).to be_empty
    end

    it "leaves legacy unverified User intact on GET /verify for add_alias and absorbs multiple Persons on POST /verify" do
      p1 = create(:person)
      a1 = create(:alias, person: p1, email: "multi-add@example.com", name: "Multi Add 1")
      a1_sibling = create(:alias, person: p1, email: "multi-add-sib@example.com", name: "Multi Add Sib")
      legacy_user = create(:user, person: p1, verified_at: nil, deleted_at: nil)
      topic = create(:topic, creator_alias: a1)
      add_sent_message(topic, a1, created_at: 10.months.ago)

      p2 = create(:person)
      a2 = create(:alias, person: p2, email: "multi-add@example.com", name: "Multi Add 2")

      token, raw = UserToken.issue!(
        purpose: "add_alias",
        user: user,
        email: "multi-add@example.com",
        ttl: 1.hour,
        metadata: { name: "Extra Requested Name" }.to_json
      )

      # GET /verify is read-only: legacy_user stays intact
      get verification_path(token: raw)
      follow_redirect!
      expect(response).to have_http_status(:ok)
      expect(User.exists?(legacy_user.id)).to be(true)

      post verification_path, params: { token: raw }
      expect(response).to redirect_to(settings_account_path)

      expect(User.exists?(legacy_user.id)).to be(false)
      expect(Person.find_by(id: p1.id)).to be_nil
      expect(Person.find_by(id: p2.id)).to be_nil
      expect(a1.reload.person_id).to eq(user.person_id)
      expect(a1.user_id).to eq(user.id)
      expect(a2.reload.person_id).to eq(user.person_id)
      expect(a2.user_id).to eq(user.id)
      expect(a1_sibling.reload.person_id).to eq(user.person_id)
      expect(a1_sibling.user_id).to be_nil
      expect(Alias.by_email("multi-add@example.com").find_by(name: "Extra Requested Name")).to be_present
      expect(token.reload).to be_consumed
    end

    it "verifies an unverified alias already on current_user.person in place without triggering guarded check" do
      ContributorMembership.create!(person: user.person, contributor_type: "core_team")
      own_unverified = create(:alias, person: user.person, user: nil, email: "own-merged@example.com", name: "Merged Alias")

      token, raw = UserToken.issue!(
        purpose: "add_alias",
        user: user,
        email: "own-merged@example.com",
        ttl: 1.hour,
        metadata: { name: "New Display Name" }.to_json
      )

      post verification_path, params: { token: raw }
      expect(response).to redirect_to(settings_account_path)

      expect(own_unverified.reload.user_id).to eq(user.id)
      expect(own_unverified.verified_at).to be_present
      expect(Alias.by_email("own-merged@example.com").find_by(name: "New Display Name")).to be_present
      expect(token.reload).to be_consumed
    end
  end

  describe "Admin::Users confirm_email and add_email" do
    let!(:admin) { create(:user, username: "adm_guard", password: "secret", password_confirmation: "secret", admin: true) }
    let!(:target_user) { create(:user, username: "target_usr", password: "secret", password_confirmation: "secret") }

    before do
      attach_verified_alias(admin, email: "adm-guard@example.com")
      attach_verified_alias(target_user, email: "target-usr@example.com")
      sign_in(email: "adm-guard@example.com")
    end

    it "handles a mixed confirm_email list with a mergeable guarded source, an inactive-User-blocked source, and a guarded source with a legacy unverified no-alias User" do
      # 1. Mergeable guarded source (no User reference)
      p_mergeable = create(:person)
      create(:alias, person: p_mergeable, email: "mixed@example.com", name: "Mergeable Guarded")
      create(:alias, person: p_mergeable, email: "mergeable-alt@example.com", name: "Mergeable Alt")
      ContributorMembership.create!(person: p_mergeable, contributor_type: "committer")

      # 2. Un-guarded source with read-only inactive User conflict (deleted User)
      p_deleted = create(:person)
      create(:alias, person: p_deleted, email: "mixed@example.com", name: "Deleted Source")
      create(:user, person: p_deleted, verified_at: Time.current, deleted_at: 2.days.ago)

      # 3. Guarded source with a legacy unverified no-alias User
      p_guarded_legacy = create(:person)
      create(:alias, person: p_guarded_legacy, email: "mixed@example.com", name: "Guarded Legacy")
      ContributorMembership.create!(person: p_guarded_legacy, contributor_type: "core_team")
      legacy_user = create(:user, person: p_guarded_legacy, verified_at: nil, deleted_at: nil)

      post confirm_email_admin_user_path(target_user), params: { email: "mixed@example.com" }
      expect(response).to have_http_status(:ok)

      # Read-only: legacy user untouched
      expect(User.exists?(legacy_user.id)).to be(true)

      # Omits Confirm association submit button
      expect(response.body).not_to include("Confirm association")

      # Lists all three Persons with contributor badges and distinct emails
      expect(response.body).to include("Person ##{p_mergeable.id}")
      expect(response.body).to include("Committer")
      expect(response.body).to include("mergeable-alt@example.com")
      expect(response.body).to include("Person ##{p_deleted.id}")
      expect(response.body).to include("Person ##{p_guarded_legacy.id}")
      expect(response.body).to include("Core Team")

      # Renders POST form to preview_admin_person_merge_path ONLY for p_mergeable
      doc = Nokogiri::HTML(response.body)
      forms = doc.css("form[method='post']")
      actions = forms.map { |f| f["action"] }
      expect(actions).to include(preview_admin_person_merge_path(p_mergeable))
      expect(actions).not_to include(preview_admin_person_merge_path(p_deleted))
      expect(actions).not_to include(preview_admin_person_merge_path(p_guarded_legacy))

      merge_form = doc.at_css("form[action='#{preview_admin_person_merge_path(p_mergeable)}']")
      expect(merge_form.at_css("input[name='target_person_id']")["value"]).to eq(target_user.person_id.to_s)
    end

    it "shows no broken merge link on confirm_email when target user has no Person record" do
      user_no_person = create(:user, username: "no_person_usr", person: nil)
      guarded = create(:person)
      create(:alias, person: guarded, email: "noperson-guarded@example.com", name: "Guarded")
      ContributorMembership.create!(person: guarded, contributor_type: "committer")

      post confirm_email_admin_user_path(user_no_person), params: { email: "noperson-guarded@example.com" }
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("Confirm association")
      expect(response.body).not_to include(preview_admin_person_merge_path(guarded))
      expect(response.body).to match(/no Person record/i)
    end

    it "refuses POST add_email on guarded archive Person even with active established sender" do
      guarded = create(:person)
      al = create(:alias, person: guarded, email: "active-guarded-admin@example.com", name: "Active Contrib")
      ContributorMembership.create!(person: guarded, contributor_type: "committer")
      topic = create(:topic, creator_alias: al)
      add_sent_message(topic, al, created_at: 10.months.ago)
      tok, = UserToken.issue!(purpose: "register", email: "active-guarded-admin@example.com", ttl: 24.hours)

      expect {
        post add_email_admin_user_path(target_user), params: { email: "active-guarded-admin@example.com" }
      }.not_to change(AdminEmailChange, :count)

      expect(response).to redirect_to(admin_users_path)
      expect(flash[:alert]).to eq(ArchivePersonClaim::ADMIN_GUARDED_PERSON_ALERT)
      expect(Person.exists?(guarded.id)).to be(true)
      expect(tok.reload).not_to be_consumed
    end

    it "prioritizes inactive User conflict over guarded Person on POST add_email without directing to Person Merge" do
      # Guarded Person with a legacy unverified no-alias User (cleanup must not run on guarded sources)
      guarded = create(:person)
      create(:alias, person: guarded, email: "inactive-wins@example.com", name: "Guarded Inactive")
      ContributorMembership.create!(person: guarded, contributor_type: "committer")
      guarded_legacy = create(:user, person: guarded, verified_at: nil, deleted_at: nil)

      # Sibling un-guarded Person with a cleanable legacy user (rollback must leave it intact)
      unguarded = create(:person)
      create(:alias, person: unguarded, email: "inactive-wins@example.com", name: "Unguarded Cleanable")
      unguarded_legacy = create(:user, person: unguarded, verified_at: nil, deleted_at: nil)

      tok, = UserToken.issue!(purpose: "register", email: "inactive-wins@example.com", ttl: 24.hours)

      expect {
        post add_email_admin_user_path(target_user), params: { email: "inactive-wins@example.com" }
      }.not_to change(AdminEmailChange, :count)

      expect(response).to redirect_to(admin_users_path)
      expect(flash[:alert]).to eq(ArchivePersonClaim::ADMIN_INACTIVE_USER_ALERT)
      expect(flash[:alert]).not_to match(/Person Merge/i)
      expect(User.exists?(guarded_legacy.id)).to be(true)
      expect(User.exists?(unguarded_legacy.id)).to be(true)
      expect(tok.reload).not_to be_consumed
    end

    it "cleans up a legacy unverified no-alias User on an un-guarded archive Person and absorbs it on POST add_email" do
      user_no_person = create(:user, username: "fresh_adm_target", person: nil)
      unguarded = create(:person)
      al = create(:alias, person: unguarded, email: "clean-unguarded@example.com", name: "Clean Unguarded")
      legacy = create(:user, person: unguarded, verified_at: nil, deleted_at: nil)

      expect {
        post add_email_admin_user_path(user_no_person), params: { email: "clean-unguarded@example.com" }
      }.to change(AdminEmailChange, :count).by(1)

      expect(response).to redirect_to(admin_users_path)
      expect(User.exists?(legacy.id)).to be(false)
      expect(Person.exists?(unguarded.id)).to be(false)
      user_no_person.reload
      expect(user_no_person.person_id).to be_present
      expect(user_no_person.person.default_alias_id).to eq(al.id)
      expect(al.reload.user_id).to eq(user_no_person.id)
      expect(al.verified_at).to be_present
    end
  end
end
