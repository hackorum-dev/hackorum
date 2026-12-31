require "rails_helper"

RSpec.describe Api::V1::PersonSerializer do
  let(:context) { Api::V1::Context.new(user: nil, token: nil, base_url: "https://hackorum.example") }
  let(:person) { create(:person) }

  def with_default_alias(person, name:, email:, sender_count: 1)
    al = create(:alias, person: person, name: name, email: email, sender_count: sender_count)
    person.update!(default_alias_id: al.id)
    person
  end

  it "gives the brief shape" do
    with_default_alias(person, name: "Alice A", email: "alice+pg@example.com")

    expect(described_class.new(person, context).brief).to eq(
      id: person.id,
      name: "Alice A",
      email: "alice+pg@example.com",
      url: "https://hackorum.example/api/v1/people/alice%2Bpg%40example.com",
      html_url: "https://hackorum.example#{context.routes.person_path('alice+pg@example.com')}"
    )
  end

  it "has no links without an alias" do
    brief = described_class.new(person, context).brief

    expect(brief).to eq(id: person.id, name: "Unknown", email: nil, url: nil, html_url: nil)
  end

  describe "without a default alias" do
    def without_default(person)
      person.update_columns(default_alias_id: nil)
      loaded = Person.preload(described_class::PRELOAD).find(person.id)
      Person.preload_public_visibility([ loaded ])
      loaded
    end

    it "uses the earliest publicly used alias ordered by created_at and id" do
      mentioned = create(:alias, person: person, name: "Mentioned", email: "a@example.com", created_at: 3.years.ago)
      Mention.create!(message: create(:message, trusted_author: true), alias: mentioned, person: person)
      create(:alias, :with_sent_messages, person: person, name: "Zed", email: "z@example.com", created_at: 2.years.ago)
      create(:alias, :with_sent_messages, person: person, name: "Bee", email: "b@example.com")

      expect(described_class.new(without_default(person), context).brief).to eq(
        id: person.id,
        name: "Mentioned",
        email: "a@example.com",
        url: "https://hackorum.example/api/v1/people/a%40example.com",
        html_url: "https://hackorum.example#{context.routes.person_path('a@example.com')}"
      )
    end

    it "hides account-only aliases that never appeared in public data" do
      create(:alias, person: person, name: "Newer", email: "a@example.com")
      create(:alias, person: person, name: "Older", email: "o@example.com", created_at: 2.years.ago)

      brief = described_class.new(without_default(person), context).brief

      expect(brief).to eq(id: person.id, name: "Unknown", email: nil, url: nil, html_url: nil)
    end

    it "runs no query on preloaded people" do
      create(:alias, :with_sent_messages, person: person, email: "b@example.com")
      loaded = without_default(person)

      expect(captured_queries { described_class.new(loaded, context).brief }).to be_empty
    end
  end
end

RSpec.describe Api::V1::BaseSerializer do
  let(:context) { Api::V1::Context.new(user: nil, token: nil, base_url: "https://hackorum.example") }
  let(:klass) do
    Class.new(described_class) do
      def brief = { id: record, url: api_url("/things/#{record}") }
      def full = brief.merge(html_url: site_url("/things/#{record}"))
    end
  end

  it "gives the full shape only when asked" do
    expect(klass.new(7, context).full).to eq(
      id: 7, url: "https://hackorum.example/api/v1/things/7", html_url: "https://hackorum.example/things/7"
    )
    expect(described_class.method_defined?(:as_json, false)).to be(false)
  end

  it "hands extras to every row" do
    tagged = Class.new(described_class) { def brief = { id: record, tag: extras[:tag] } }

    expect(tagged.new(1, context).extras).to eq({})
    expect(tagged.new(1, context, tag: "x").brief).to eq(id: 1, tag: "x")
    expect(tagged.brief_list([ 1, 2 ], context, tag: "x")).to eq([ { id: 1, tag: "x" }, { id: 2, tag: "x" } ])
  end
end
