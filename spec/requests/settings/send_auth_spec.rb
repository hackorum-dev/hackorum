# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Settings::SendAuth", type: :request do
  let(:user) { create(:user) }
  let!(:enrollment) { create(:user_feature, user: user, feature: "email_sending") }
  let!(:identity) { authorized(user, "one@example.com") }

  before { sign_in_as(user) }

  def authorized(owner, email)
    create(:identity, user: owner, email: email, refresh_token: "r", access_token: "a",
           access_token_expires_at: 1.hour.from_now, send_authorized_at: 1.hour.ago)
  end

  def break_tokens(identity)
    Identity.connection.execute("UPDATE identities SET refresh_token = 'broken', access_token = 'broken' WHERE id = #{identity.id}")
  end

  describe "DELETE /settings/send_auth/:identity_id" do
    it "revokes the identity here and at google" do
      allow(OAuth::GoogleHttp).to receive(:post_form)
      delete settings_send_auth_path(identity_id: identity.id)

      identity.reload
      expect(identity.refresh_token).to be_nil
      expect(identity.access_token).to be_nil
      expect(identity.access_token_expires_at).to be_nil
      expect(identity.send_revoked_at).not_to be_nil
      expect(response).to redirect_to(settings_account_path)
      expect(OAuth::GoogleHttp).to have_received(:post_form).with(Identity::REVOKE_URL, token: "r")
    end

    it "revokes locally even when google revoke fails" do
      allow(OAuth::GoogleHttp).to receive(:post_form).and_raise(SocketError, "down")
      delete settings_send_auth_path(identity_id: identity.id)
      expect(identity.reload.refresh_token).to be_nil
      expect(identity.send_revoked_at).not_to be_nil
    end

    it "revokes tokens that can not be decrypted" do
      break_tokens(identity)
      delete settings_send_auth_path(identity_id: identity.id)
      expect(response).to redirect_to(settings_account_path)
      expect(identity.reload.refresh_token).to be_nil
    end

    it "requires authentication" do
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(nil)
      allow_any_instance_of(ApplicationController).to receive(:user_signed_in?).and_return(false)
      delete settings_send_auth_path(identity_id: identity.id)
      expect(response).to have_http_status(:found)
      expect(identity.reload.refresh_token).to eq("r")
    end

    it "forbids revoking another user's identity" do
      other_identity = authorized(create(:user), "other@example.com")
      delete settings_send_auth_path(identity_id: other_identity.id)
      expect(other_identity.reload.refresh_token).to eq("r")
    end

    it "works without the feature" do
      enrollment.destroy!
      allow(OAuth::GoogleHttp).to receive(:post_form)
      delete settings_send_auth_path(identity_id: identity.id)
      expect(identity.reload.refresh_token).to be_nil
    end
  end

  describe "GET /settings/account" do
    def forms
      get settings_account_path
      expect(response).to have_http_status(:ok)
      Nokogiri::HTML(response.body).css("form").map { |form| form["action"] }
    end

    it "has a revoke button for each stored authorization, and can always authorize another one" do
      second = authorized(user, "two@example.com")
      create(:identity, user: user, email: "login-only@example.com")

      expect(forms.grep(/send_auth/)).to contain_exactly(
        settings_send_auth_path(identity_id: identity.id), settings_send_auth_path(identity_id: second.id)
      )
      expect(forms).to include("/auth/google_oauth2?send=1")
    end

    it "shows a stored authorization without the feature, but no way to authorize" do
      enrollment.destroy!
      expect(forms).to include(settings_send_auth_path(identity_id: identity.id))
      expect(forms).not_to include("/auth/google_oauth2?send=1")

      identity.drop_grant!
      get settings_account_path
      expect(response.body).not_to include("Email sending")
    end

    it "opens with tokens that can not be decrypted" do
      break_tokens(identity)
      expect(forms).to include(settings_send_auth_path(identity_id: identity.id))
    end
  end
end
