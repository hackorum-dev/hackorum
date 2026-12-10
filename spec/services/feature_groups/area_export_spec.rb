require "rails_helper"

RSpec.describe FeatureGroups::AreaExport do
  let(:since) { Time.zone.parse("2023-05-22") }

  def thread(last: Time.zone.parse("2024-01-01"), human: false, kind: "feature")
    topic = create(:topic)
    topic.update_columns(last_message_at: last)
    create(:classification_state, topic:, kind:, size: ("minor" if kind == "feature"), enhancement: (false if kind == "feature"), human:)
    topic
  end

  def ids = described_class.rows(since:).map { |r| r[:topic_id] }

  it "includes only threads without an area since the date" do
    area = create(:feature_group, name: "Replication", area: true)
    unparented = create(:feature_group, name: "Loose")
    under = create(:feature_group, name: "Sub", parent: area)
    none = thread
    loose = thread
    placed = thread
    below = thread
    thread(last: Time.zone.parse("2023-01-01"))
    create(:feature_group_topic, feature_group: unparented, topic: loose)
    create(:feature_group_topic, feature_group: area, topic: placed)
    create(:feature_group_topic, feature_group: under, topic: below)
    expect(ids).to contain_exactly(none.id, loose.id)
  end

  it "skips human states and topics without a state" do
    thread(human: true)
    create(:topic).update_columns(last_message_at: Time.zone.parse("2024-01-01"))
    expect(ids).to be_empty
  end

  it "fills the fields" do
    topic = thread
    group = create(:feature_group, name: "Loose")
    create(:feature_group_topic, feature_group: group, topic:)
    create(:message, topic:, body: "Hello\n> quoted\nworld", created_at: 2.days.ago)
    create(:classification_run, topic:, result: { "feature_name" => "old" }, created_at: 3.days.ago)
    create(:classification_run, topic:, result: { "feature_name" => "new" })
    row = described_class.rows(since:).first
    expect(row).to include(topic_id: topic.id, title: topic.title, kind: "feature", size: "minor", feature_name: "new", before: "Loose")
    expect(row[:first_message]).to include("Hello").and(include("world")).and(satisfy { |v| !v.include?("quoted") })
  end

  it "hints dominant source dirs from commits and patches" do
    topic = thread
    commit = create(:commit)
    create(:commit_topic, commit:, topic:)
    %w[src/backend/replication/a.c src/backend/replication/b.c contrib/foo/x.c README].each { |p| CommitFile.create!(commit:, path: p) }
    msg = create(:message, topic:)
    create(:patch_submission_file, message: msg, path: "src/bin/psql/q.c")
    expect(described_class.rows(since:).first[:file_hint]).to eq(%w[src/backend/replication contrib/foo src/bin/psql])
  end

  it "has an empty hint and null feature_name when nothing is known" do
    thread
    expect(described_class.rows(since:).first).to include(file_hint: [], feature_name: nil, before: nil)
  end
end
