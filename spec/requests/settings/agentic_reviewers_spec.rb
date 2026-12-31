require "rails_helper"

RSpec.describe "Settings::AgenticReviewers", type: :request do
  let(:user) { create(:user, username: "ownerjoe") }

  def with_feature(u)
    create(:user_feature, user: u, feature: "agentic_reviews")
    u
  end

  def make_reviewer(owner, name: "rev-#{SecureRandom.hex(3)}", colors: { "bug" => "red" })
    AgenticReviewer.create!(user: owner, name: name, category_colors: colors)
  end

  # Another request changes something after this one read the account. Not over ActiveRecord, that would empty the query cache.
  def before_the_lock(sql)
    allow(User).to receive(:lock_accounts).and_wrap_original do |original, *users|
      ActiveRecord::Base.connection.raw_connection.exec(sql)
      original.call(*users)
    end
  end

  describe "what is taken away while the request runs" do
    let(:foreign) { make_reviewer(create(:user)) }
    let(:own) { make_reviewer(with_feature(user)) }

    it "does not change reviewers of others without the admin rights", :aggregate_failures do
      user.update!(admin: true)
      token = ApiToken.issue!(user: foreign.user, name: "runner", agentic_reviewer: foreign).first
      sign_in_as(user)
      before_the_lock("UPDATE users SET admin = false WHERE id = #{user.id}")
      requests = [
        -> { post disable_settings_agentic_reviewer_path(foreign) },
        -> { post enable_settings_agentic_reviewer_path(foreign) },
        -> { delete settings_agentic_reviewer_token_path(foreign, token) }
      ]
      requests.each do |request|
        user.update_columns(admin: true)
        expect { request.call }.not_to change { [ foreign.reload.attributes, token.reload.revoked_at ] }
        expect(response).to redirect_to(root_path)
      end
    end

    it "neither creates a token nor enables a reviewer without the feature", :aggregate_failures do
      own.disable!(by: user)
      sign_in_as(user)
      before_the_lock("DELETE FROM user_features")
      requests = [
        -> { post settings_agentic_reviewer_tokens_path(own), params: { name: "runner" } },
        -> { post enable_settings_agentic_reviewer_path(own) }
      ]
      requests.each do |request|
        UserFeature.find_or_create_by!(user: user, feature: "agentic_reviews")
        expect { request.call }.not_to change { [ own.reload.disabled_at, ApiToken.count, AccessMail.count ] }
        expect(response).to redirect_to(settings_agentic_reviewers_path)
        expect(flash[:alert]).to eq("Not authorized.")
      end
    end

    it "does not lift what an admin disabled meanwhile" do
      own.disable!(by: user)
      admin = create(:user, admin: true)
      sign_in_as(user)
      before_the_lock("UPDATE agentic_reviewers SET disabled_by_id = #{admin.id}")
      post enable_settings_agentic_reviewer_path(own)
      expect(flash[:alert]).to eq("Only an admin can enable this reviewer.")
      expect(own.reload.disabled_at).to be_present
    end
  end

  it "redirects guests to sign in" do
    get settings_agentic_reviewers_path
    expect(response).to redirect_to(new_session_path)
  end

  context "without the feature" do
    before { sign_in_as(user) }

    it "redirects index with an alert" do
      get settings_agentic_reviewers_path
      expect(response).to redirect_to(settings_root_path)
      expect(flash[:alert]).to eq("Not authorized.")
    end
  end

  context "with a reviewer from before the feature was taken away" do
    let!(:reviewer) { make_reviewer(user, name: "old bot") }
    let!(:token) { ApiToken.issue!(user: user, name: "runner", agentic_reviewer: reviewer).first }

    before { sign_in_as(user) }

    it "shows the own reviewers without what needs the feature", :aggregate_failures do
      make_reviewer(create(:user), name: "foreign bot")

      get settings_agentic_reviewers_path

      page = Nokogiri::HTML(response.body)
      expect(page.text).to include("old bot", "runner")
      expect(page.text).not_to include("foreign bot")
      targets = page.css(".settings-page form").map { |form| form["action"] } + page.css(".settings-page a").map { |a| a["href"] }
      expect(targets).to include(disable_settings_agentic_reviewer_path(reviewer), settings_agentic_reviewer_token_path(reviewer, token))
      expect(targets).not_to include(new_settings_agentic_reviewer_path)
      expect(targets).not_to include(edit_settings_agentic_reviewer_path(reviewer))
      expect(targets).not_to include(settings_agentic_reviewer_tokens_path(reviewer))
      expect(page.css(%(a[href="#{settings_agentic_reviewers_path}"]))).to be_present
    end

    it "revokes a token" do
      delete settings_agentic_reviewer_token_path(reviewer, token)
      expect(token.reload.revoked_at).to be_present
    end

    it "disables a reviewer, but does not enable it" do
      post disable_settings_agentic_reviewer_path(reviewer)
      expect(reviewer.reload.disabled_at).to be_present

      get settings_agentic_reviewers_path
      expect(response.body).not_to include(enable_settings_agentic_reviewer_path(reviewer))

      post enable_settings_agentic_reviewer_path(reviewer)
      expect(response).to redirect_to(settings_root_path)
      expect(reviewer.reload.disabled_at).to be_present
    end

    it "refuses to create and change reviewers and to create tokens", :aggregate_failures do
      get new_settings_agentic_reviewer_path
      expect(response).to redirect_to(settings_root_path)
      get edit_settings_agentic_reviewer_path(reviewer)
      expect(response).to redirect_to(settings_root_path)

      expect {
        post settings_agentic_reviewers_path, params: { agentic_reviewer: { name: "new bot" } }
        post settings_agentic_reviewer_tokens_path(reviewer), params: { name: "x" }
      }.to change(AgenticReviewer, :count).by(0).and change(ApiToken, :count).by(0)

      patch settings_agentic_reviewer_path(reviewer), params: { agentic_reviewer: { name: "renamed" } }
      expect(reviewer.reload.name).to eq("old bot")
    end

    it "does not reach the reviewers of others", :aggregate_failures do
      other = make_reviewer(create(:user))
      other_token = ApiToken.issue!(user: other.user, name: "x", agentic_reviewer: other).first

      post disable_settings_agentic_reviewer_path(other)
      expect(response).to have_http_status(:not_found)
      delete settings_agentic_reviewer_token_path(other, other_token)
      expect(response).to have_http_status(:not_found)
    end
  end

  context "with the feature" do
    before do
      with_feature(user)
      sign_in_as(user)
    end

    it "creates a reviewer with a category map" do
      post settings_agentic_reviewers_path, params: {
        agentic_reviewer: { name: "Bot One", homepage_url: "https://example.com" },
        category_colors: [
          { category: "bug", color: "red" },
          { category: "nit", color: "gray" },
          { category: "", color: "red" }
        ]
      }
      expect(response).to redirect_to(settings_agentic_reviewers_path)
      reviewer = user.agentic_reviewers.last
      expect(reviewer.name).to eq("Bot One")
      expect(reviewer.category_colors).to eq("bug" => "red", "nit" => "gray")
    end

    it "updates the colors" do
      reviewer = make_reviewer(user)
      patch settings_agentic_reviewer_path(reviewer), params: {
        agentic_reviewer: { name: reviewer.name, homepage_url: "" },
        category_colors: [ { category: "bug", color: "orange" } ]
      }
      expect(response).to redirect_to(settings_agentic_reviewers_path)
      expect(reviewer.reload.category_colors).to eq("bug" => "orange")
    end

    it "re-renders with the error when removing a used category" do
      reviewer = make_reviewer(user)
      allow_any_instance_of(AgenticReviewer).to receive(:categories_in_use).and_return(Set["bug"])
      patch settings_agentic_reviewer_path(reviewer), params: {
        agentic_reviewer: { name: reviewer.name },
        category_colors: [ { category: "nit", color: "gray" } ]
      }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("bug is used by stored reviews")
      expect(reviewer.reload.category_colors).to eq("bug" => "red")
    end

    it "404s on another user's reviewer" do
      other = make_reviewer(create(:user))
      get edit_settings_agentic_reviewer_path(other)
      expect(response).to have_http_status(:not_found)
      post disable_settings_agentic_reviewer_path(other)
      expect(response).to have_http_status(:not_found)
      expect(other.reload.disabled_at).to be_nil
    end

    it "lists own reviewers only" do
      make_reviewer(user, name: "mine")
      make_reviewer(create(:user), name: "theirs")
      get settings_agentic_reviewers_path
      expect(response.body).to include("mine")
      expect(response.body).not_to include("theirs")
      expect(response.body).to include("/api/v1/agentic_reviews")
      expect(response.body).to include(api_docs_path)
    end

    it "disables then enables" do
      reviewer = make_reviewer(user)
      post disable_settings_agentic_reviewer_path(reviewer)
      expect(reviewer.reload.disabled_at).to be_present
      post enable_settings_agentic_reviewer_path(reviewer)
      expect(reviewer.reload.disabled_at).to be_nil
    end

    it "refuses owner enable of an admin-disabled reviewer" do
      reviewer = make_reviewer(user)
      reviewer.disable!(by: create(:user, admin: true))
      post enable_settings_agentic_reviewer_path(reviewer)
      expect(response).to redirect_to(settings_agentic_reviewers_path)
      expect(flash[:alert]).to be_present
      expect(reviewer.reload.disabled_at).to be_present
    end

    it "does not let the owner lift an admin disable by disabling then enabling" do
      admin = create(:user, admin: true)
      reviewer = make_reviewer(user)
      reviewer.disable!(by: admin)
      post disable_settings_agentic_reviewer_path(reviewer)
      post enable_settings_agentic_reviewer_path(reviewer)
      reviewer.reload
      expect(reviewer.disabled_at).to be_present
      expect(reviewer.disabled_by).to eq(admin)
    end

    context "tokens" do
      let(:reviewer) { make_reviewer(user) }

      it "issues a token and shows it once" do
        expect {
          post settings_agentic_reviewer_tokens_path(reviewer), params: { name: "ci", expires_in: "30" }
        }.to change { reviewer.api_tokens.count }.by(1)
        expect(response).to have_http_status(:ok)
        expect(response.body[/hko_[A-Za-z0-9_-]+/]).to be_present
        expect(response.headers["Cache-Control"]).to include("no-store")
        expect(ApiToken.last.agentic_reviewer).to eq(reviewer)

        get settings_agentic_reviewers_path
        expect(response.body).to include("ci")
        expect(response.body).not_to match(/hko_[A-Za-z0-9_-]{10,}/)
      end

      it "does not list reviewer tokens on the api tokens page" do
        ApiToken.issue!(user: user, name: "revtok", agentic_reviewer: reviewer)
        get settings_api_tokens_path
        expect(response.body).not_to include("revtok")
      end

      it "limits tokens per reviewer" do
        ApiToken::MAX_PER_USER.times { |i| ApiToken.issue!(user: user, name: "t#{i}", agentic_reviewer: reviewer) }
        expect {
          post settings_agentic_reviewer_tokens_path(reviewer), params: { name: "more" }
        }.not_to change(ApiToken, :count)
        expect(response).to redirect_to(settings_agentic_reviewers_path)
      end

      it "does not count reviewer tokens against user tokens" do
        ApiToken::MAX_PER_USER.times { |i| ApiToken.issue!(user: user, name: "t#{i}", agentic_reviewer: reviewer) }
        expect {
          post settings_api_tokens_path, params: { name: "mine" }
        }.to change(ApiToken, :count).by(1)
      end

      it "revokes a reviewer token" do
        token, raw = ApiToken.issue!(user: user, name: "ci", agentic_reviewer: reviewer)
        delete settings_agentic_reviewer_token_path(reviewer, token)
        expect(response).to redirect_to(settings_agentic_reviewers_path)
        expect(ApiToken.authenticate(raw)).to be_nil
      end

      it "does not revoke through the api tokens controller" do
        token, raw = ApiToken.issue!(user: user, name: "ci", agentic_reviewer: reviewer)
        delete settings_api_token_path(token)
        expect(response).to have_http_status(:not_found)
        expect(ApiToken.authenticate(raw)).to eq(token)
      end

      it "404s on another user's reviewer" do
        other = make_reviewer(create(:user))
        post settings_agentic_reviewer_tokens_path(other), params: { name: "x" }
        expect(response).to have_http_status(:not_found)
      end
    end
  end

  context "as admin" do
    let(:admin) { create(:user, admin: true) }
    before { sign_in_as(admin) }

    it "sees all reviewers with owner and can enable an admin-disabled one" do
      reviewer = make_reviewer(user, name: "theirs")
      reviewer.disable!(by: admin)
      get settings_agentic_reviewers_path
      expect(response.body).to include("theirs")
      expect(response.body).to include("ownerjoe")
      post enable_settings_agentic_reviewer_path(reviewer)
      expect(reviewer.reload.disabled_at).to be_nil
    end

    it "cannot issue a token for another user's reviewer" do
      reviewer = make_reviewer(user)
      expect {
        post settings_agentic_reviewer_tokens_path(reviewer), params: { name: "ci" }
      }.not_to change(ApiToken, :count)
      expect(response).to have_http_status(:not_found)
    end

    it "cannot edit another user's reviewer" do
      reviewer = make_reviewer(user, name: "theirs")
      get edit_settings_agentic_reviewer_path(reviewer)
      expect(response).to have_http_status(:not_found)
      patch settings_agentic_reviewer_path(reviewer), params: { agentic_reviewer: { name: "mine" } }
      expect(response).to have_http_status(:not_found)
      expect(reviewer.reload.name).to eq("theirs")
    end

    it "can revoke a token and disable a reviewer" do
      reviewer = make_reviewer(user)
      token, raw = ApiToken.issue!(user: user, name: "ci", agentic_reviewer: reviewer)
      delete settings_agentic_reviewer_token_path(reviewer, token)
      expect(token.reload.revoked_at).to be_present
      expect(ApiToken.authenticate(raw)).to be_nil
      post disable_settings_agentic_reviewer_path(reviewer)
      expect(reviewer.reload.disabled_at).to be_present
    end
  end
end
