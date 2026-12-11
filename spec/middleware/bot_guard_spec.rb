require "rails_helper"

RSpec.describe BotGuard do
  it "sits after the session store and before Rack::Attack" do
    names = Rails.application.middleware.map(&:name)

    expect(names).to include("BotGuard")
    expect(names.index("BotGuard")).to be > names.index("ActionDispatch::Session::CookieStore")
    expect(names.index("BotGuard")).to be < names.index("Rack::Attack")
  end

  it "puts the check endpoint behind Rack::Attack" do
    names = Rails.application.middleware.map(&:name)

    expect(names).to include("BotGuard::CheckEndpoint")
    expect(names.index("BotGuard::CheckEndpoint")).to be > names.index("Rack::Attack")
    expect(names.index("BotGuard::CheckEndpoint")).to be < names.index("OmniAuth::Builder")
  end

  describe ".busy_page" do
    around do |example|
      described_class.instance_variable_set(:@busy_pages, nil)
      example.run
    ensure
      described_class.instance_variable_set(:@busy_pages, nil)
    end

    it "inserts the script verbatim" do
      allow(described_class).to receive(:check_script).and_return('a = "\\0 \\& \\1";')

      expect(described_class.busy_page(:check)).to include('<script data-hk-mode="check">a = "\\0 \\& \\1";</script>')
    end

    it "marks a no-reload page" do
      expect(described_class.busy_page(:wait, reload: false)).to include('data-hk-mode="wait" data-hk-reload="false"')
      expect(described_class.busy_page(:wait)).not_to include("data-hk-reload")
    end
  end
end
