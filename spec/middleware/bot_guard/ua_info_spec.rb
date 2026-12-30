require "rails_helper"

RSpec.describe BotGuard::UaInfo do
  let(:min) { { "chrome" => 131, "edge" => 131, "firefox" => 133, "safari" => 18 } }
  let(:mac_chrome) { "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Safari/537.36" }
  let(:win_chrome_120) { "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36" }
  let(:edge_122) { "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36 Edg/122.0.0.0" }
  let(:safari_17) { "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.2 Safari/605.1.15" }
  let(:safari_18) { "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Safari/605.1.15" }
  let(:firefox_120) { "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:120.0) Gecko/20100101 Firefox/120.0" }
  let(:amazonbot) { "Mozilla/5.0 AppleWebKit/600.2.5 (KHTML, like Gecko) Version/8.0.2 Safari/600.2.5 (Amazonbot/0.1; +https://developer.amazon.com/support/amazonbot)" }
  let(:perplexity) { "Mozilla/5.0 (compatible; PerplexityBot/1.0; +https://perplexity.ai/perplexitybot)" }

  def info(ua) = described_class.new(ua, min)

  describe "#crawler_family" do
    it "names bots" do
      expect(info(perplexity).crawler_family).to eq("perplexitybot")
      expect(info(amazonbot).crawler_family).to eq("amazonbot")
      expect(info("Mozilla/5.0 (compatible; ExaSearchBot/1.0; +https://crawler.exa.ai/)").crawler_family).to eq("exasearchbot")
    end

    it "names known non-browser clients" do
      expect(info("curl/8.5.0").crawler_family).to eq("curl")
      expect(info("python-requests/2.31").crawler_family).to eq("python-requests")
    end

    it "is nil for browsers and blanks" do
      expect(info(mac_chrome).crawler_family).to be_nil
      expect(info("").crawler_family).to be_nil
      expect(info(nil).crawler_family).to be_nil
    end
  end

  describe "#outdated?" do
    it "flags old browsers" do
      [ win_chrome_120, edge_122, safari_17, firefox_120 ].each do |ua|
        expect(info(ua).outdated?).to be(true), ua
      end
    end

    it "passes current browsers, blanks and crawlers" do
      [ mac_chrome, safari_18, "", nil, perplexity, amazonbot ].each do |ua|
        expect(info(ua).outdated?).to be(false), ua.inspect
      end
    end
  end

  describe "#unsupported?" do
    def request(ua) = ActionDispatch::Request.new(Rack::MockRequest.env_for("/", "HTTP_USER_AGENT" => ua))

    it "follows allow_browser modern" do
      chrome_119 = mac_chrome.sub("Chrome/150", "Chrome/119")

      expect(info(chrome_119).unsupported?(request(chrome_119))).to be(true)
      expect(info(mac_chrome).unsupported?(request(mac_chrome))).to be(false)
      expect(info("").unsupported?(request(""))).to be(false)
    end
  end

  describe "length limit" do
    def request(ua) = ActionDispatch::Request.new(Rack::MockRequest.env_for("/", "HTTP_USER_AGENT" => ua))

    it "treats values up to 512 bytes as normal" do
      exact_crawler = "#{'a' * 509}bot"
      expect(exact_crawler.bytesize).to eq(512)
      ua_info = info(exact_crawler)

      expect(ua_info.oversized?).to be(false)
      expect(ua_info.crawler_family).to eq(exact_crawler)
      expect(ua_info.log_value).to eq(exact_crawler)

      exact_old_chrome = "#{win_chrome_120.sub('Chrome/120', 'Chrome/119')} #{'x' * (512 - win_chrome_120.bytesize - 1)}"
      expect(exact_old_chrome.bytesize).to eq(512)
      expect(info(exact_old_chrome).oversized?).to be(false)
      expect(info(exact_old_chrome).unsupported?(request(exact_old_chrome))).to be(true)
    end

    it "measures the limit in bytes rather than characters" do
      within = "\u2603" * 170
      over = "\u2603" * 171
      expect(within.length).to eq(170)
      expect(within.bytesize).to eq(510)
      expect(over.length).to eq(171)
      expect(over.bytesize).to eq(513)

      expect(described_class.oversized?(within)).to be(false)
      expect(described_class.oversized?(over)).to be(true)
      expect(info(over).oversized?).to be(true)
      expect(info(over).log_value).to eq("[oversized:513B]")
    end

    it "never parses or matches oversized UAs" do
      expect(UserAgent).not_to receive(:parse)
      expect(ActionController::AllowBrowser::BrowserBlocker).not_to receive(:new)

      [
        "Googlebot/2.1 #{'x' * 500}",
        "#{'x' * 500} PerplexityBot/1.0",
        "#{win_chrome_120.sub('Chrome/120', 'Chrome/119')} #{'x' * 500}",
        "a/1 " * 20_480
      ].each do |ua|
        expect(ua.bytesize).to be > 512
        ua_info = info(ua)
        expect(ua_info.oversized?).to be(true)
        expect(ua_info.crawler_family).to be_nil
        expect(ua_info.outdated?).to be(false)
        expect(ua_info.unsupported?(request(ua))).to be(false)
        expect(ua_info.log_value).to eq("[oversized:#{ua.bytesize}B]")
      end
    end

    it "guards unsupported? even when request UA alone is oversized" do
      expect(ActionController::AllowBrowser::BrowserBlocker).not_to receive(:new)
      big = "a/1 " * 200
      expect(info("").unsupported?(request(big))).to be(false)
    end
  end
end
