# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Rack::MiniProfiler authorization", type: :request do
  before do
    @orig_cb = Rack::MiniProfiler.config.pre_authorize_cb
    @orig_storage_instance = Rack::MiniProfiler.config.storage_instance
    @mp = Rails.application.app
    @mp = @mp.instance_variable_get(:@app) while @mp && !@mp.is_a?(Rack::MiniProfiler)
    raise "Rack::MiniProfiler middleware not found" unless @mp

    @orig_mw_storage = @mp.instance_variable_get(:@storage)
    memory_store = Rack::MiniProfiler::MemoryStore.new
    Rack::MiniProfiler.config.pre_authorize_cb = ->(_) { true }
    Rack::MiniProfiler.config.storage_instance = memory_store
    @mp.instance_variable_set(:@storage, memory_store)
    allow(Rails.env).to receive(:production?).and_return(true)
  end

  after do
    Rack::MiniProfiler.config.pre_authorize_cb = @orig_cb
    Rack::MiniProfiler.config.storage_instance = @orig_storage_instance
    @mp.instance_variable_set(:@storage, @orig_mw_storage) if @mp
  end

  it "keeps snapshots disabled by default and blocks guests and non-admins" do
    expect(Rack::MiniProfiler.config.authorization_mode).to eq(:allow_authorized)
    expect(Rack::MiniProfiler.config.snapshot_every_n_requests).to eq(-1)

    cookies["__profilin"] = "p=t"

    get root_path
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include("mini-profiler")
    expect(response.headers).not_to have_key("x-miniprofiler-ids")

    get "/mini-profiler-resources/snapshots"
    expect(response).to have_http_status(:not_found)

    user = create(:user, admin: false)
    sign_in_as(user)
    cookies["__profilin"] = "p=t"

    get root_path
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include("mini-profiler")
    expect(response.headers).not_to have_key("x-miniprofiler-ids")

    get "/mini-profiler-resources/snapshots"
    expect(response).to have_http_status(:not_found)
  end

  it "authorizes admins in production mode" do
    admin = create(:user, admin: true)
    sign_in_as(admin)

    get root_path
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include("mini-profiler")
    expect(response.headers).not_to have_key("x-miniprofiler-ids")

    get root_path
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("mini-profiler")
    expect(response.headers).to have_key("x-miniprofiler-ids")
  end
end
