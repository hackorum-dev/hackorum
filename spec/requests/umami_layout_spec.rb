require "rails_helper"

RSpec.describe "Umami layout hooks", type: :request do
  around { |ex| with_env("UMAMI_WEBSITE_ID" => "site-1") { ex.run } }

  it "marks guests and wires the before-send hook" do
    get root_path

    expect(response.body).to include('data-auth="guest"')
    expect(response.body).to include('data-before-send="hkUmamiBeforeSend"')
    hook = response.body.index("window.hkUmamiBeforeSend")
    umami = response.body.index("data-website-id")
    expect(hook).to be_present
    expect(hook).to be < umami
  end

  it "marks signed in users as members" do
    sign_in_as(create(:user))
    get root_path

    expect(response.body).to include('data-auth="member"')
    expect(response.body).not_to include("data-tag=")
  end

  it "mentions the tracked flags on the privacy page" do
    get help_path("privacy")

    expect(response.body).to include("whether you are logged in")
    expect(response.body).to include("mouse movement")
    expect(response.body).not_to include("yes/no flags")
  end
end
