require "rails_helper"

RSpec.describe BotGuard do
  it "sits after the session store and before Rack::Attack" do
    names = Rails.application.middleware.map(&:name)

    expect(names).to include("BotGuard")
    expect(names.index("BotGuard")).to be > names.index("ActionDispatch::Session::CookieStore")
    expect(names.index("BotGuard")).to be < names.index("Rack::Attack")
  end
end
