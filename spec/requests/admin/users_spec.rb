# frozen_string_literal: true

require 'rails_helper'

RSpec.describe "Admin::Users", type: :request do
  def sign_in(email:, password: "secret")
    post session_path, params: { email: email, password: password }
    expect(response).to redirect_to(root_path)
  end

  def attach_verified_alias(user, email:)
    al = create(:alias, user: user, email: email)
    user.person.update!(default_alias_id: al.id) if user.person&.default_alias_id.nil?
    Alias.by_email(email).update_all(verified_at: Time.current)
    al
  end

  let!(:admin) { create(:user, password: "secret", password_confirmation: "secret", admin: true, username: "admin_user") }
  let!(:regular_user) { create(:user, password: "secret", password_confirmation: "secret", admin: false, username: "regular_user") }

  before do
    attach_verified_alias(admin, email: "admin@example.com")
    attach_verified_alias(regular_user, email: "regular@example.com")
  end

  describe "access control" do
    it "redirects non-admin users" do
      sign_in(email: "regular@example.com")
      get admin_users_path
      expect(response).to redirect_to(root_path)
    end
  end

  describe "GET /admin/users" do
    before { sign_in(email: "admin@example.com") }

    it "shows all email addresses for a user" do
      create(:alias, user: regular_user, person: regular_user.person, email: "second@example.com", name: "Second")

      get admin_users_path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("regular@example.com")
      expect(response.body).to include("second@example.com")
    end
  end

  describe "POST /admin/users/:id/toggle_admin" do
    before { sign_in(email: "admin@example.com") }

    it "grants admin to a regular user" do
      expect { post toggle_admin_admin_user_path(regular_user) }
        .to change { regular_user.reload.admin? }.from(false).to(true)

      expect(response).to redirect_to(admin_users_path)
      follow_redirect!
      expect(response.body).to include("now")
    end

    it "refuses to toggle own admin status" do
      expect { post toggle_admin_admin_user_path(admin) }
        .not_to change { admin.reload.admin? }

      expect(response).to redirect_to(admin_users_path)
      follow_redirect!
      expect(response.body).to include("cannot change your own")
    end
  end

  describe "POST /admin/users/:id/confirm_email" do
    before { sign_in(email: "admin@example.com") }

    it "shows confirmation page for a new email" do
      post confirm_email_admin_user_path(regular_user), params: { email: "new@example.com" }
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("new@example.com")
      expect(response.body).to include("Confirm association")
    end

    it "warns when the email belongs to another user" do
      other = create(:user, username: "other_person")
      attach_verified_alias(other, email: "taken@example.com")

      post confirm_email_admin_user_path(regular_user), params: { email: "taken@example.com" }
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("already linked to another user")
      expect(response.body).not_to include("Confirm association")
    end
  end

  describe "POST /admin/users/:id/add_email" do
    before { sign_in(email: "admin@example.com") }

    it "creates a new alias for the user when email has no existing aliases, with an audit record", :aggregate_failures do
      expect {
        post add_email_admin_user_path(regular_user), params: { email: "brand-new@example.com" }
      }.to change { Alias.by_email("brand-new@example.com").count }.by(1)

      expect(response).to redirect_to(admin_users_path)

      al = Alias.by_email("brand-new@example.com").first
      expect(al.user_id).to eq(regular_user.id)
      expect(al.person_id).to eq(regular_user.person_id)
      expect(al.verified_at).to be_present

      record = AdminEmailChange.sole
      expect(record.performed_by).to eq(admin)
      expect(record.target_user).to eq(regular_user)
      expect(record.email).to eq("brand-new@example.com")
      expect(record.created_new_alias).to be true
      expect(record.aliases_attached).to eq(0)
    end

    it "attaches existing unowned aliases to the user, with an audit record", :aggregate_failures do
      orphan = create(:alias, email: "orphan@example.com", name: "Orphan Alias")

      expect {
        post add_email_admin_user_path(regular_user), params: { email: "orphan@example.com" }
      }.not_to change { Alias.count }

      expect(response).to redirect_to(admin_users_path)

      orphan.reload
      expect(orphan.user_id).to eq(regular_user.id)
      expect(orphan.person_id).to eq(regular_user.person_id)
      expect(orphan.verified_at).to be_present

      record = AdminEmailChange.sole
      expect(record.performed_by).to eq(admin)
      expect(record.target_user).to eq(regular_user)
      expect(record.email).to eq("orphan@example.com")
      expect(record.created_new_alias).to be false
      expect(record.aliases_attached).to eq(1)
    end

    it "moves commit credits off the orphaned person" do
      orphan = create(:alias, email: "committer@example.com", name: "Committer Alias")
      commit_person = create(:commit_person, person: orphan.person)
      old_person_id = orphan.person_id

      post add_email_admin_user_path(regular_user), params: { email: "committer@example.com" }
      expect(response).to redirect_to(admin_users_path)

      expect(commit_person.reload.person_id).to eq(regular_user.person_id)
      expect(Person.find_by(id: old_person_id)).to be_nil
    end

    it "refuses when email belongs to another user" do
      other = create(:user)
      attach_verified_alias(other, email: "owned@example.com")

      expect {
        post add_email_admin_user_path(regular_user), params: { email: "owned@example.com" }
      }.not_to change { AdminEmailChange.count }

      expect(response).to redirect_to(admin_users_path)
      follow_redirect!
      expect(response.body).to include("linked to another account")

      expect(Alias.by_email("owned@example.com").first.user_id).to eq(other.id)
    end

    it "does not create an audit record when email is blank" do
      expect {
        post add_email_admin_user_path(regular_user), params: { email: "" }
      }.not_to change { AdminEmailChange.count }

      expect(response).to redirect_to(admin_users_path)
    end

    it "consumes pending register and add_alias tokens for the normalized email" do
      other = create(:user, username: "other_tok")
      reg_tok, = UserToken.issue!(purpose: "register", email: " AdminClaim@Example.com ", ttl: 24.hours)
      add_tok, = UserToken.issue!(purpose: "add_alias", user: other, email: "adminclaim@example.com", ttl: 1.hour)

      post add_email_admin_user_path(regular_user), params: { email: "ADMINCLAIM@example.com" }
      expect(response).to redirect_to(admin_users_path)
      expect(reg_tok.reload).to be_consumed
      expect(add_tok.reload).to be_consumed
    end
  end

  describe "GET /admin/users search" do
    before { sign_in(email: "admin@example.com") }

    let!(:searchable) do
      user = create(:user, password: "secret", password_confirmation: "secret", username: "searchable_user")
      attach_verified_alias(user, email: "findme@example.com")
      create(:alias, user: user, person: user.person, email: "alt@elsewhere.test", name: "Alternate Name")
      user
    end

    it "matches on a username substring, an alias email that is not the default and an alias name", :aggregate_failures do
      get admin_users_path(q: "searchable")
      expect(response.body).to include("searchable_user")
      expect(response.body).not_to include("regular_user")

      get admin_users_path(q: "elsewhere.test")
      expect(response.body).to include("searchable_user")
      expect(response.body).not_to include("regular_user")

      get admin_users_path(q: "Alternate")
      expect(response.body).to include("searchable_user")
    end

    it "treats LIKE wildcards as literal characters" do
      get admin_users_path(q: "%")

      expect(response.body).not_to include("searchable_user")
      expect(response.body).not_to include("regular_user")
    end
  end

  describe "GET /admin/users pagination" do
    before { sign_in(email: "admin@example.com") }

    it "splits the list across pages" do
      stub_const("Admin::UsersController::PER_PAGE", 1)

      # explicit, distinct timestamps: the factory default is the same
      # 1.month.ago for every user, which leaves the page split undefined
      newest = create(:user, password: "secret", password_confirmation: "secret",
                             username: "newest_user", created_at: 1.minute.ago)
      attach_verified_alias(newest, email: "newest@example.com")
      admin.update_columns(created_at: 2.months.ago)
      regular_user.update_columns(created_at: 3.months.ago)

      get admin_users_path
      expect(response.body).to include("newest_user")
      expect(response.body).not_to include("regular_user")

      get admin_users_path(page: 3)
      expect(response.body).to include("regular_user")
      expect(response.body).not_to include("newest_user")
    end
  end
end
