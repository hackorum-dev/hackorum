require "rails_helper"

RSpec.describe "API v1 per-user thread state", type: :request do
  let(:sender) { create(:alias, :with_sent_messages, name: "Alice A", email: "alice@example.org") }
  let(:user) { create(:user, username: "alice") }
  let(:other) { create(:user, username: "bob") }
  let(:headers) { bearer(user) }

  def row(topic)
    data.find { |entry| entry["id"] == topic.id }
  end

  def thread(messages: 3, at: 2.days.ago, **attrs)
    topic = create(:topic, creator_alias: sender, **attrs)
    Array.new(messages) { |i| create(:message, topic: topic, sender: sender, created_at: at + i.minutes) }
    topic.reload
  end

  def message_ids(topic)
    topic.messages.order(:created_at, :id).pluck(:id)
  end

  def read(topic, first, last = first, by: user)
    ids = message_ids(topic)
    MessageReadRange.add_range(user: by, topic: topic, start_id: ids[first], end_id: ids[last])
  end

  def aware(topic, by: user)
    ThreadAwareness.mark_until(user: by, topic: topic, until_message_id: topic.last_message_id)
  end

  def without_me(value)
    case value
    when Hash then value.except("me").transform_values { |child| without_me(child) }
    when Array then value.map { |child| without_me(child) }
    else value
    end
  end

  describe "me on GET /topics" do
    it "is the caller's state with a token" do
      topic = thread
      fresh = thread(at: 1.day.ago)
      read(topic, 0, 1)
      aware(topic)
      create(:topic_star, user: user, topic: topic)
      create(:note, topic: topic, author: user)
      create(:note, topic: topic, author: other, global: true)
      create(:note, topic: topic, author: other)

      get "/api/v1/topics", headers: headers

      expect(response).to have_http_status(:ok)
      expect(ids).to eq([ fresh.id, topic.id ])
      expect(row(topic)["me"]).to eq("starred" => true, "ignored" => false, "status" => "reading",
                                     "read_count" => 2, "unread_count" => 1, "note_count" => 2)
      expect(row(fresh)["me"]).to eq("starred" => false, "ignored" => false, "status" => "new",
                                     "read_count" => 0, "unread_count" => 3, "note_count" => 0)
    end

    it "answers a user without state as it answers anyone, apart from me" do
      create(:patch_ci_repo_state)
      topic = thread(slug: "plain")
      create(:topic_mailing_list, topic: topic, mailing_list: create(:mailing_list))
      thread(at: 3.days.ago)
      read(topic, 0, by: other)
      create(:topic_ignore, user: other, topic: topic)
      user

      [ "/api/v1/topics", "/api/v1/topics?q=discussion", "/api/v1/topics?sort=created&limit=1",
        "/api/v1/topics/#{topic.id}", "/api/v1/topics/plain", "/api/v1/people/alice@example.org/topics" ].each do |path|
        get path
        anonymous = body
        get path, headers: headers
        signed_in = body

        expect(response).to have_http_status(:ok), path
        if path.include?("limit=1")
          cursors = [ anonymous, signed_in ].map { |answer| answer.delete("next_cursor") }
          expect(cursors.uniq.size).to eq(2)
        end
        expect(without_me(signed_in)).to eq(without_me(anonymous)), path
        rows = anonymous["data"] || [ anonymous ]
        expect(rows).not_to be_empty, path
        expect(rows.map { |entry| entry.fetch("me") }).to all(be_nil), path
        expect((signed_in["data"] || [ signed_in ]).map { |entry| entry.fetch("me") }).to all(be_a(Hash)), path
      end
    end
  end

  describe "the ignore filter on GET /topics" do
    let!(:plain) { thread(at: 4.days.ago, title: "vacuum plain") }
    let!(:ignored) { thread(at: 3.days.ago, title: "vacuum ignored") }
    let!(:kept) { thread(at: 2.days.ago, title: "vacuum ignored and starred") }

    before do
      create(:topic_ignore, user: user, topic: ignored)
      create(:topic_ignore, user: user, topic: kept)
      create(:topic_star, user: user, topic: kept)
    end

    it "hides ignored topics from their owner only, starred ones stay" do
      get "/api/v1/topics", headers: headers
      expect(ids).to eq([ kept.id, plain.id ])
      expect(row(kept)["me"]).to include("starred" => true, "ignored" => true)

      get "/api/v1/topics"
      expect(ids).to eq([ kept.id, ignored.id, plain.id ])

      get "/api/v1/topics", headers: bearer(other)
      expect(ids).to eq([ kept.id, ignored.id, plain.id ])
      expect(data.map { |entry| entry["me"]["ignored"] }).to eq([ false, false, false ])
    end

    it "does not apply to a person's topics" do
      get "/api/v1/people/alice@example.org/topics", headers: headers

      expect(ids).to eq([ kept.id, ignored.id, plain.id ])
      expect(row(ignored)["me"]).to include("ignored" => true, "status" => "new", "unread_count" => 3)
      expect(row(ignored)).to have_key("participation")

      get "/api/v1/people/alice@example.org/topics"
      expect(data.map { |entry| entry.fetch("me") }).to eq([ nil, nil, nil ])
    end
  end

  describe "me on GET /topics/{id}" do
    it "has the list state and the first unread message" do
      topic = thread(messages: 4)
      read(topic, 0, 1)
      read(topic, 3)
      read(topic, 0, 3, by: other)
      create(:topic_ignore, user: user, topic: topic)

      get "/api/v1/topics/#{topic.id}", headers: headers

      expect(response).to have_http_status(:ok)
      expect(body["me"]).to eq(
        "starred" => false, "ignored" => true, "status" => "reading", "read_count" => 3, "unread_count" => 1,
        "note_count" => 0, "first_unread_message_id" => message_ids(topic)[2]
      )

      get "/api/v1/topics/#{topic.id}", headers: bearer(other)
      expect(body["me"]).to include("status" => "read", "ignored" => false, "unread_count" => 0,
                                    "first_unread_message_id" => nil)
    end

    it "gives null for a topic without messages" do
      topic = create(:topic, creator_alias: sender)

      get "/api/v1/topics/#{topic.id}", headers: headers

      expect(body["me"]).to include("status" => "new", "unread_count" => 0, "first_unread_message_id" => nil)
    end
  end

  describe "Vary and caching" do
    around do |example|
      limits = Rails.configuration.x.api_rate_limit
      old_store = Rack::Attack.cache.store
      old_limits = [ limits.anonymous, limits.token ]
      Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new
      example.run
    ensure
      Rack::Attack.cache.store = old_store
      limits.anonymous, limits.token = old_limits
    end

    def vary
      response.headers["Vary"].to_s.split(/\s*,\s*/)
    end

    it "sends Vary: Authorization on every answer, errors included" do
      topic = thread

      requests = {
        "/api/v1/topics" => 200, "/api/v1/topics/#{topic.id}" => 200, "/api/v1/mailing_lists" => 200,
        "/api/v1/topics?nope=1" => 400, "/api/v1/topics?cursor=x" => 400, "/api/v1/me" => 401,
        "/api/v1/topics/0" => 404, "/api/v1/nothing/here" => 404, "/api/v1/openapi.json" => 200
      }
      requests.each do |path, status|
        [ {}, headers ].each do |caller|
          next if path == "/api/v1/me" && caller.any?

          get path, headers: caller
          expect(response.status).to eq(status), path
          expect(vary).to include("Authorization"), path
        end
      end

      get "/api/v1/topics", headers: { "Authorization" => "Bearer hko_nope" }
      expect(response).to have_http_status(:unauthorized)
      expect(vary).to include("Authorization")

      merged = create(:topic, creator_alias: sender, merged_into_topic_id: topic.id)
      get "/api/v1/topics/#{merged.id}", headers: headers
      expect(response).to have_http_status(:moved_permanently)
      expect(vary).to include("Authorization")
    end

    it "sends it on a throttled answer" do
      Rails.configuration.x.api_rate_limit.anonymous = 1
      get "/api/v1/topics"

      get "/api/v1/topics"

      expect(response).to have_http_status(:too_many_requests)
      expect(vary).to include("Authorization")
    end

    it "never marks an answer that depends on the token as public" do
      topic = thread

      [ "/api/v1/topics", "/api/v1/topics/#{topic.id}", "/api/v1/people/alice@example.org/topics",
        "/api/v1/me" ].each do |path|
        get path, headers: headers

        expect(response).to have_http_status(:ok), path
        expect(response.headers["Cache-Control"].to_s).not_to include("public"), path
      end
    end
  end
end
