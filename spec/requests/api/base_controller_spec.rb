require "rails_helper"

RSpec.describe Api::V1::BaseController, type: :controller do
  controller(described_class) do
    query_params :plain, paged: true, on: :index
    query_params :name, :q, :body, paged: true, on: %i[show edit]
    cursor_per_caller on: :show

    def index
      rows, cursor = paginate(ApiToken.all, columns: %w[api_tokens.last_used_at api_tokens.id],
                              not_null: [ "api_tokens.last_used_at" ]) { |relation| relation.includes(:user) }
      preloaded = rows.all? { |row| row.association(:user).loaded? }
      if params[:plain]
        render_page(rows.map { |row| { name: row.name, preloaded: preloaded } }, cursor)
      else
        render_page(rows, cursor) { |row| { name: row.name } }
      end
    end

    def show
      render json: { scope: cursor_scope, name: string_param(:name, max: 5) }
    end

    def edit
      show
    end
  end

  describe "paging" do
    before do
      user = create(:user)
      [ nil, 2.days.ago, 1.day.ago ].each_with_index do |used, i|
        ApiToken.issue!(user: user, name: "t#{i}").first.update_columns(last_used_at: used)
      end
    end

    it "renders already serialized hashes without a block" do
      get :index, params: { plain: 1, limit: 1 }

      body = JSON.parse(response.body)
      expect(body["data"]).to eq([ { "name" => "t2", "preloaded" => true } ])
      expect(body["next_cursor"]).to be_a(String)
    end

    it "maps records through the block" do
      get :index, params: { limit: 5 }

      expect(JSON.parse(response.body)).to eq("data" => [ { "name" => "t2" }, { "name" => "t1" } ], "next_cursor" => nil)
    end
  end

  describe "#cursor_scope" do
    let(:alice) { ApiToken.issue!(user: create(:user), name: "a").last }
    let(:bob) { ApiToken.issue!(user: create(:user), name: "b").last }

    def scope(action, token: nil, **params)
      request.env.delete(Api::RequestToken::ENV_KEY)
      request.headers["Authorization"] = token && "Bearer #{token}"
      get action, params: { id: "1", **params }
      expect(response).to have_http_status(:ok)
      JSON.parse(response.body)["scope"]
    end

    it "is the action, its path and its filters, but not the page, the limit or the body" do
      base = scope(:show, q: "a", name: "x")

      expect(scope(:show, name: "x", q: "a", limit: "5", cursor: "c", body: "full")).to eq(base)
      expect(scope(:show, q: "b", name: "x")).not_to eq(base)
      expect(scope(:show, q: "a")).not_to eq(base)
      expect(scope(:show, id: "2", q: "a", name: "x")).not_to eq(base)
      expect(scope(:edit, q: "a", name: "x")).not_to eq(base)
    end

    it "has the caller only where the action declares it" do
      expect(scope(:show, token: alice)).not_to eq(scope(:show, token: bob))
      expect(scope(:show, token: alice)).not_to eq(scope(:show))
      expect(scope(:edit, token: alice)).to eq(scope(:edit, token: bob))
    end
  end

  describe "#string_param" do
    it "takes one string within its limit, without a NUL byte" do
      get :show, params: { id: "1", name: "abc" }
      expect(JSON.parse(response.body)["name"]).to eq("abc")

      { "a\0b" => "name has a NUL byte", [ "a" ] => "name must be a single value", { "a" => "b" } => "name must be a single value",
        "abcdef" => "name is too long, at most 5 characters" }.each do |value, message|
        get :show, params: { id: "1", name: value }

        expect(response).to have_http_status(:bad_request)
        expect(JSON.parse(response.body)["error"]).to eq("code" => "invalid_parameter", "message" => message)
      end
    end
  end
end
