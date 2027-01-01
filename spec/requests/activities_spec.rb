require "rails_helper"

RSpec.describe "Activities", type: :request do
  def sign_in(email:, password: "secret")
    post session_path, params: { email: email, password: password }
    expect(response).to redirect_to(root_path)
  end

  def sign_in_as(user)
    delete session_path
    email = "#{user.username}@example.com"
    unless Alias.by_email(email).exists?
      row = create(:alias, user: user, email: email)
      user.person.update!(default_alias_id: row.id) if user.person.default_alias_id.nil?
      Alias.by_email(email).update_all(verified_at: Time.current)
    end
    sign_in(email: email)
  end

  def activity_page(user, **params)
    sign_in_as(user)
    get activities_path, params: params
    expect(response).to have_http_status(:ok)
    response.body
  end

  def entry_link(page)
    Nokogiri::HTML(page).at_css(".activity-title a")
  end

  let!(:topic) { create(:topic, title: "Thread with a note") }
  let!(:author) { create(:user, username: "alice", password: "secret", password_confirmation: "secret") }
  let!(:reader) { create(:user, username: "bob", password: "secret", password_confirmation: "secret") }
  let!(:team) { create(:team, name: "reviewers") }
  let(:missing) { "Content not available anymore." }

  before do
    create(:team_member, team: team, user: author, role: "admin")
    create(:team_member, team: team, user: reader, role: "member")
  end

  def write_note(body)
    NoteBuilder.new(author: author).create!(topic: topic, body: body)
  end

  def expect_shown(page)
    expect(page).to include("the zebra plan", "#todo", "Thread with a note")
    expect(page).not_to include(missing)
  end

  def expect_withheld(page)
    expect(page).to include("Note mentioned", missing)
    expect(page).not_to include("zebra", "#todo", "Thread with a note")
  end

  it "shows a mentioned user the snippet and the tags of the note" do
    write_note("the zebra plan @bob #todo")

    expect_shown(activity_page(reader))
    expect_shown(activity_page(reader, q: "zebra"))
    expect(activity_page(reader, q: "giraffe")).not_to include("Note mentioned")
  end

  it "withholds the note after the user's mention was removed" do
    note = write_note("the zebra plan @bob #todo")
    sign_in_as(reader)
    delete note_mention_path(note.note_mentions.sole)
    expect(note.note_mentions.count).to eq(0)
    expect(reader.activities.visible.where(subject: note)).to exist

    expect_withheld(activity_page(reader))
    expect(activity_page(reader, q: "zebra")).not_to include("Note mentioned", "zebra plan", missing)
    expect_shown(activity_page(author))
    expect_shown(activity_page(author, q: "zebra"))
  end

  it "withholds the note after the user left the mentioned team" do
    note = write_note("the zebra plan @reviewers #todo")
    expect_shown(activity_page(reader))

    delete settings_team_team_member_path(team, team.team_members.find_by!(user: reader))
    expect(team.team_members.where(user: reader)).not_to exist
    expect(reader.activities.visible.where(subject: note)).to exist

    expect_withheld(activity_page(reader))
    expect(activity_page(reader, q: "zebra")).not_to include("Note mentioned", "zebra plan", missing)
    expect_shown(activity_page(author))
  end

  it "asks for the visible notes once, however many entries there are" do
    3.times { |i| write_note("the zebra plan #{i} @bob #todo") }
    sign_in_as(reader)

    queries = captured_queries { get activities_path }

    expect(response.body.scan("the zebra plan").size).to eq(3)
    expect(queries.grep(/nm_user/).size).to eq(1)
  end

  describe "opening an entry" do
    def entry_of(user, note)
      user.activities.visible.find_by!(subject: note)
    end

    it "links to the note, and marks the entry read only by a POST", :aggregate_failures do
      note = write_note("the zebra plan @bob #todo")
      other = write_note("the lion plan @bob")
      link = entry_link(activity_page(reader, q: "zebra"))
      url = read_activity_path(entry_of(reader, note))

      expect(link["href"]).to eq(topic_path(topic, anchor: "thread-notes"))
      expect(link["data-activity-link-url-value"]).to eq(url)

      get link["href"]
      get url
      expect(response).to have_http_status(:not_found)
      expect(entry_of(reader, note).read_at).to be_nil

      post url, headers: { "Accept" => "application/json" }
      expect(response).to have_http_status(:no_content)
      expect(entry_of(reader, note).read_at).to be_present
      expect(entry_of(reader, other).read_at).to be_nil
    end

    it "links to the message of a note and of a new message" do
      message = create(:message, topic: topic)
      NoteBuilder.new(author: author).create!(topic: topic, message: message, body: "the zebra plan @bob")
      expect(entry_link(activity_page(reader))["href"]).to eq(topic_path(topic, anchor: "message-#{message.id}"))

      Activity.delete_all
      create(:activity, user: reader, subject: message, activity_type: "topic_message_received")
      expect(entry_link(activity_page(reader))["href"]).to eq(topic_path(topic, anchor: "message-#{message.id}"))
    end

    it "marks all entries about the same note, and none of another user" do
      note = write_note("the zebra plan @bob #todo")
      entry = entry_of(reader, note)
      second = entry.dup.tap(&:save!)
      foreign = entry_of(author, note).tap { |row| row.update!(read_at: nil) }
      sign_in_as(reader)

      post read_activity_path(entry)
      expect([ entry, second ].map { |row| row.reload.read_at }).to all(be_present)

      post read_activity_path(foreign)
      expect(response).to have_http_status(:not_found)
      expect(foreign.reload.read_at).to be_nil
    end

    it "offers only the button for a note the user can no longer see, and leads back to the list", :aggregate_failures do
      note = write_note("the zebra plan @bob #todo")
      sign_in_as(reader)
      delete note_mention_path(note.note_mentions.sole)
      entry = entry_of(reader, note)
      html = activity_page(reader)
      expect(entry_link(html)).to be_nil
      expect(html).not_to include(topic_path(topic))

      post read_activity_path(entry)

      expect(response).to redirect_to(activities_path)
      expect(entry.reload.read_at).to be_present
      follow_redirect!
      expect(response.body).to include(missing)
      expect(response.body).not_to include("zebra", "Thread with a note", "Mark read")
    end

    it "withholds a deleted note and offers to mark it read, and only that one", :aggregate_failures do
      note = write_note("the zebra plan @bob #todo")
      note.update_columns(deleted_at: Time.current)

      html = activity_page(reader)
      expect_withheld(html)
      page = Nokogiri::HTML(html)
      form = page.at_css(".activity-card form:has(.activity-mark-read)")

      expect(form.text).to eq("Mark read")
      expect(form["method"]).to eq("post")
      expect(form["action"]).to eq(read_activity_path(entry_of(reader, note)))
      expect(page.css(".activity-mark-read").size).to eq(1)

      write_note("the lion plan @bob")
      expect(Nokogiri::HTML(activity_page(reader)).css(".activity-mark-read").size).to eq(1)
    end
  end

  describe "bug changes" do
    it "shows the thread title and the change line, and opens the triage page" do
      state = seeded
      state.topic.update!(title: "Crash in vacuum")
      Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: author)
      Bugs::Log.record!(topic_id: state.topic_id, kind: "edit", user: reader, diff: { "impact" => %w[low high] })

      page = activity_page(author)
      expect(page).to include("Bug classification changed", "Crash in vacuum", "bob changed impact low -&gt; high")

      expect(entry_link(page)["href"]).to eq(topic_path(state.topic, triage: "open"))
    end

    it "withholds the line once the thread is held" do
      state = seeded
      Bugs::Log.record!(topic_id: state.topic_id, kind: "agree", user: author)
      Bugs::Log.record!(topic_id: state.topic_id, kind: "edit", user: reader, diff: { "impact" => %w[low high] })
      create(:triage_hold, topic: state.topic)

      expect(activity_page(author)).to include(missing)
      post read_activity_path(author.activities.sole)
      expect(response).to redirect_to(activities_path)
    end
  end

  describe "classification and tree changes" do
    it "shows a classification change on a thread that is not a bug" do
      state = create(:classification_state, kind: "docs")
      state.topic.update!(title: "Doc tweak")
      Wiki::Log.record!(domain: "classification", topic_id: state.topic_id, kind: "agree", user: author)
      Wiki::Log.record!(domain: "classification", topic_id: state.topic_id, kind: "edit", user: reader,
                        diff: { "kind" => %w[docs refactor] })

      page = activity_page(author)
      expect(page).to include("Doc tweak")
      expect(page).not_to include(missing)
      expect(entry_link(page)["href"]).to eq(topic_path(state.topic))
    end

    it "links a tree change to the page of the feature" do
      group = create(:feature_group)
      Wiki::Log.record!(domain: "tree", kind: "agree", feature_group_id: group.id, user: author)
      Wiki::Log.record!(domain: "tree", kind: "rename", feature_group_id: group.id, user: reader,
                        diff: { "name" => %w[a b] })

      expect(entry_link(activity_page(author))["href"]).to eq(feature_group_path(group.slug))
    end

    it "offers only the button when the group is gone" do
      group = create(:feature_group)
      Wiki::Log.record!(domain: "tree", kind: "agree", feature_group_id: group.id, user: author)
      Wiki::Log.record!(domain: "tree", kind: "rename", feature_group_id: group.id, user: reader,
                        diff: { "name" => %w[a b] })
      WikiEdit.where(feature_group_id: group.id).update_all(feature_group_id: nil, topic_id: create(:topic).id)

      page = activity_page(author)
      expect(page).to include(missing)
      expect(entry_link(page)).to be_nil

      post read_activity_path(author.activities.sole)
      expect(response).to redirect_to(activities_path)
    end
  end
end
