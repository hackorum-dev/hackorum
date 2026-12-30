# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Settings::SavedSearchPreferences", type: :request do
  def sign_in(user)
    al = create(:alias, user: user, email: "login-#{user.id}@example.com")
    user.person.update!(default_alias_id: al.id) if user.person.default_alias_id.nil?
    Alias.by_email(al.email).update_all(verified_at: Time.current)
    user.update!(password: "secret", password_confirmation: "secret") unless user.password_digest.present?
    post session_path, params: { email: al.email, password: "secret" }
  end

  describe "POST /settings/saved_search_preferences" do
    it "hides a saved search" do
      user = create(:user)
      saved_search = create(:saved_search)
      sign_in(user)

      expect {
        post settings_saved_search_preferences_path, params: { saved_search_id: saved_search.id, hidden: true }
      }.to change(SavedSearchPreference, :count).by(1)

      pref = SavedSearchPreference.last
      expect(pref.saved_search).to eq(saved_search)
      expect(pref.user).to eq(user)
      expect(pref.hidden).to be true
    end

    it "shows a previously hidden search" do
      user = create(:user)
      saved_search = create(:saved_search)
      pref = create(:saved_search_preference, user: user, saved_search: saved_search, hidden: true)
      sign_in(user)

      post settings_saved_search_preferences_path, params: { saved_search_id: saved_search.id, hidden: false }

      expect(pref.reload.hidden).to be false
    end

    it "hides a team-specific saved search for a team member" do
      user = create(:user)
      team = create(:team)
      create(:team_member, team: team, user: user)
      saved_search = create(:saved_search, scope: "team", team: team)
      sign_in(user)

      expect {
        post settings_saved_search_preferences_path, params: { saved_search_id: saved_search.id, hidden: true }
      }.to change(SavedSearchPreference, :count).by(1)

      pref = SavedSearchPreference.last
      expect(pref.hidden).to be true
    end

    it "hides a team template saved search" do
      user = create(:user)
      saved_search = create(:saved_search, scope: "team", team: nil)
      sign_in(user)

      expect {
        post settings_saved_search_preferences_path, params: { saved_search_id: saved_search.id, hidden: true }
      }.to change(SavedSearchPreference, :count).by(1)

      pref = SavedSearchPreference.last
      expect(pref.hidden).to be true
    end

    it "rejects hiding a search not visible to the user" do
      user = create(:user)
      other_user = create(:user)
      saved_search = create(:saved_search, scope: "user", user: other_user)
      sign_in(user)

      expect {
        post settings_saved_search_preferences_path, params: { saved_search_id: saved_search.id, hidden: true }
      }.not_to change(SavedSearchPreference, :count)

      expect(response).to have_http_status(:not_found)
    end

    it "redirects guests to new_session_path" do
      saved_search = create(:saved_search)

      post settings_saved_search_preferences_path, params: { saved_search_id: saved_search.id, hidden: true }

      expect(response).to redirect_to(new_session_path)
    end
  end

  describe "a default search as home page" do
    let(:user) { create(:user) }
    let(:team) { create(:team) }
    let(:saved_search) { create(:saved_search, scope: "team", team: team, query: "title:x") }

    before do
      create(:saved_search_preference, user: user, saved_search: saved_search, default: true)
      sign_in(user)
    end

    it "opens for a member of the team" do
      create(:team_member, team: team, user: user)

      get root_path

      expect(response).to redirect_to(search_topics_path(saved_search_id: saved_search.id))
    end

    it "is the topic list if the search is not visible any more" do
      get root_path

      expect(response).to have_http_status(:ok)
    end
  end
end
