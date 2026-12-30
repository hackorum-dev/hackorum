# frozen_string_literal: true

require "rails_helper"

RSpec.describe QuotedEmailFormatter do
  describe "#reference_map" do
    it "collects single and multi-line reference definitions" do
      body = <<~BODY
        [1] Bertrand's hide everything idea -
        https://www.postgresql.org/message-id/Z3fimYj0fbkLmWJb%40ip-10-97-1-34.eu-west-3.compute.internal

        [2]: https://example.com/ref2
      BODY

      formatter = described_class.new(body)

      expect(formatter.reference_map["1"]).to eq("Bertrand's hide everything idea - https://www.postgresql.org/message-id/Z3fimYj0fbkLmWJb%40ip-10-97-1-34.eu-west-3.compute.internal")
      expect(formatter.reference_map["2"]).to eq("https://example.com/ref2")
    end

    it "collects definitions when the URL is on the next non-empty line" do
      body = <<~BODY
        References:
        [1]
        https://github.com/postgres/postgres/blob/master/src/backend/access/transam/multixact.c#L2925-L2948
      BODY

      formatter = described_class.new(body)

      expect(formatter.reference_map["1"]).to include("multixact.c#L2925-L2948")
    end

    it "ignores definitions inside quoted text" do
      body = <<~BODY
        > [9]: https://example.com/old

        [1]: https://example.com/fresh
      BODY

      formatter = described_class.new(body)

      expect(formatter.reference_map.key?("9")).to be_falsey
      expect(formatter.reference_map["1"]).to eq("https://example.com/fresh")
    end
  end

  describe "#to_html" do
    it "renders jammed inline references with hover text and keeps URLs clickable" do
      body = <<~BODY
        There are several earlier discussions[2][3]

        [2]: https://example.com/ref2
        [3] explanation line
            continues here
      BODY

      html = described_class.new(body).to_html

      expect(html.scan(/inline-reference/).size).to eq(2)
      expect(html).to include(%q(href="https://example.com/ref2"))
      expect(html).to include(%q(explanation line continues here))
    end

    it "does not link inline references inside quoted text" do
      body = <<~BODY
        > This references [2] but comes from earlier thread

        Direct ref [1] should link

        [1]: https://example.com/ref1
        [2]: https://example.com/ref2
      BODY

      html = described_class.new(body).to_html

      refs = Nokogiri::HTML.fragment(html).css(".inline-reference").map { |r| r.children.first.text }
      expect(refs).to eq([ "[1]" ])
    end

    it "wires inline references to the hover-popover controller" do
      body = <<~BODY
        See [1]

        [1]: https://example.com/ref1
      BODY
      ref = Nokogiri::HTML.fragment(described_class.new(body).to_html).at_css(".inline-reference")

      expect(ref["data-controller"]).to eq("hover-popover")
      expect(ref["data-action"]).to eq("mouseenter->hover-popover#show mouseleave->hover-popover#scheduleHide")
      expect(ref.at_css(".reference-hover")["data-hover-popover-target"]).to eq("popover")
    end

    it "rewrites known message-id links to local resolver" do
      body = <<~BODY
        See https://www.postgresql.org/message-id/flat/abcd%40example.com and also https://postgr.es/m/efgh%40example.com
      BODY

      html = described_class.new(body).to_html

      resolver_path_one = Rails.application.routes.url_helpers.message_by_id_path(message_id: "abcd@example.com")
      resolver_path_two = Rails.application.routes.url_helpers.message_by_id_path(message_id: "efgh@example.com")

      expect(html).to include(resolver_path_one)
      expect(html).to include(resolver_path_two)
    end

    it "preserves plus signs in message-id rewriting" do
      body = <<~BODY
        See https://www.postgresql.org/message-id/CAJ7c6TPDOYBYrnCAeyndkBktO0WG2xSdYduTF0nxq+vfkmTF5Q@mail.gmail.com
      BODY

      html = described_class.new(body).to_html

      resolver_path = Rails.application.routes.url_helpers.message_by_id_path(message_id: "CAJ7c6TPDOYBYrnCAeyndkBktO0WG2xSdYduTF0nxq+vfkmTF5Q@mail.gmail.com")

      expect(html).to include(resolver_path)
    end

    it "escapes link urls once and leaves wrapping punctuation outside" do
      body = "See <https://example.com/a?x=1&y=2> and (https://example.com/b).\n"
      html = described_class.new(body).to_html

      expect(html).to include(%q(href="https://example.com/a?x=1&amp;y=2"))
      expect(html).to include(%q(href="https://example.com/b"))
      expect(html).to include("&lt;<a ")
      expect(html).to include("</a>&gt;")
      expect(html).not_to include("&amp;amp;")
    end

    it "does not put reference markup inside a link" do
      body = <<~BODY
        Look at https://example.com/x[1]y and [1]

        [1]: https://example.com/ref
      BODY
      html = described_class.new(body).to_html
      doc = Nokogiri::HTML.fragment(html)

      expect(doc.css("a").map { |a| a["href"] }).to include("https://example.com/x[1]y")
      expect(html.scan(/inline-reference/).size).to eq(1)
    end
  end
end

RSpec.describe QuotedEmailFormatter, "render limits" do
  it "abandons repeated tooltips, repeated definitions and quote expansion" do
    definition = "[1] https://example.com/" + "a" * 5000
    bodies = [
      "hello " + "[1]" * 1600 + "\n" + definition,
      "[1]\n" * 1600 + definition,
      (">" * 64 + "x\ny\n") * 20,
      "[1] \n" * 200_000
    ]
    bodies.each do |body|
      html = described_class.new(body).to_html
      expect(html).to eq("<pre class=\"message-plain\">\n#{ERB::Util.h(body)}</pre>")
      expect(html.bytesize).to be <= [ 16 * body.bytesize + 1024, 8.megabytes ].min
    end
  end

  it "keeps invalid escapes external at either decode step" do
    %w[https://postgr.es/m/%ff%fe https://postgr.es/m/%25ff https://example.com/%ff].each do |url|
      html = described_class.new("see #{url}?a&b").to_html
      expect(html).to include(%(href="#{url}?a&amp;b"))
    end
  end

  it "consumes all quote markers but only opens 64 levels" do
    html = described_class.new(">" * 100_000 + "x\ny").to_html
    expect(html.scan("<blockquote>").size).to eq(64)
    expect(html).to include("<p>x</p>", "<p>y</p>")
  end

  it "formats up to the exact input limit" do
    expect(described_class.new("a" * 1.megabyte).to_html).to start_with("<p>")
  end
end
