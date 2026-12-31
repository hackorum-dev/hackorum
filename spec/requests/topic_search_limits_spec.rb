require "rails_helper"

RSpec.describe "Topic search limits", type: :request do
  it "counts conditions and phrases before resolving authors" do
    query = ([ '"two words"' ] * 31 + [ "from:alice[messages:2]" ]).join(" ")
    expect_any_instance_of(Search::ValueResolver).not_to receive(:resolve_author)
    get search_topics_path(q: query)
    expect(response.body).to include("32 terms")
    expect(response.body).not_to include('data-controller="new-topics-banner"')
    expect { Api::TopicList.new(q: query) }.to raise_error(Api::TopicList::InvalidQuery, /32 terms/)
  end

  it "counts updated topics using the search language" do
    create(:topic, title: "vacuum", last_message_at: 1.minute.ago)
    get new_topics_count_topics_path(q: "title:vacuum", viewing_since: 1.hour.ago.iso8601)
    expect(response.body).to include("1 topic updated")
  end

  it "probes messages by topic for combined text and author filters" do
    stub_const("Search::ValueResolver::AUTHOR_LIST_LIMIT", 1)
    authors = create_list(:alias, 2, name: "Example Writer")
    title = create(:topic, title: "vacuum")
    body = create(:topic, title: "another subject")
    create(:message, topic: title, sender: authors.first)
    create(:message, topic: body, sender: authors.last, body: "vacuum")
    relation = Api::TopicList.new(q: "from:Writer vacuum").relation
    expect(relation.to_sql).to include("messages.topic_id = topics.id", "messages.sender_person_id IN")
    expect(relation.to_sql).not_to include(" UNION ")
    expect(relation).to match_array([ title, body ])
  end

  it "keeps the broad author probe when excluding a single author" do
    stub_const("Search::ValueResolver::AUTHOR_LIST_LIMIT", 1)
    authors = create_list(:alias, 2, name: "Example Writer")
    editor = create(:alias, name: "Example Editor")
    kept, excluded = authors.map do |sender|
      create(:message, sender:, topic: create(:topic, title: "vacuum")).topic
    end
    create(:message, topic: excluded, sender: editor)

    relation = Api::TopicList.new(q: "from:Writer -from:Editor vacuum").relation
    expect(relation).to eq([ kept ])
    expect(relation.to_sql).to include("IS TRUE")
  end

  it "keeps the broad author set independent of attachment joins" do
    stub_const("Search::ValueResolver::AUTHOR_LIST_LIMIT", 1)
    authors = create_list(:alias, 2, :with_sent_messages, name: "Example Writer")
    message = create(:message, sender: authors.last)
    create(:attachment, message:)
    relation = Api::TopicList.new(q: "from:Writer has:attachment").relation
    expect(relation.to_sql).to include("IS TRUE")
    expect(relation.to_sql).not_to include("messages.topic_id = topics.id")
    expect(relation).to eq([ message.topic ])
  end

  it "keeps the sender index available for a bounded author list in either order" do
    stub_const("Search::ValueResolver::AUTHOR_LIST_LIMIT", 2)
    broad = create_list(:alias, 3, name: "Example Writer")
    narrow = create_list(:alias, 2, name: "Example Editor")
    topic = create(:topic, title: "vacuum")
    create(:message, topic:, sender: broad.last)
    create(:message, topic:, sender: narrow.last)
    [ "from:Writer from:Editor vacuum", "from:Editor from:Writer vacuum" ].each do |query|
      relation = Api::TopicList.new(q: query).relation
      expect(relation.to_sql).not_to include("IS TRUE")
      expect(relation).to eq([ topic ])
    end
  end

  it "keeps broad author matches in a subquery" do
    stub_const("Search::ValueResolver::AUTHOR_LIST_LIMIT", 2)
    people = create_list(:alias, 3, :with_sent_messages, name: "Example Writer").map(&:person_id)
    relation = Api::TopicList.new(q: "starter:Writer").relation
    expect(relation.to_sql).to include('SELECT DISTINCT "aliases"."person_id"')
    topics = people.map { |id| create(:topic, creator_person_id: id) }
    expect(relation).to match_array(topics)
  end
end

RSpec.describe "Updated topic counts", type: :request do
  it "applies ignore rules to the index and direct searches" do
    user = create(:user)
    topic = create(:topic, title: "vacuum", last_message_at: 1.minute.ago)
    TopicIgnore.create!(user:, topic:)
    sign_in_as(user)
    [ nil, "title:vacuum" ].each do |query|
      get new_topics_count_topics_path(q: query, viewing_since: 1.hour.ago.iso8601)
      expect(response.body.strip).to be_empty
    end
  end

  it "returns a search error for an invalid poll" do
    get new_topics_count_topics_path(q: "plan " * 33)
    expect(response.status).to eq(422)
    expect(response.body).to include("32 terms")
  end
end
