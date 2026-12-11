require "rails_helper"

RSpec.describe "Thread page triage links", type: :request do
  let(:topic) { create(:topic).tap { |t| create(:message, topic: t) } }
  let(:admin) { create(:user, admin: true) }

  def sidebar
    Nokogiri::HTML(response.body).css(".sidebar-block").find { |b| b.at_css(".sidebar-block-label")&.text == "Triage" }
  end

  it "is absent for non-admins when the only run is held" do
    create(:triage_run, topic:, verdict: "confirmed_bug", held: "security")
    get topic_path(topic)
    expect(sidebar).to be_nil
    sign_in_as(create(:user))
    get topic_path(topic)
    expect(sidebar).to be_nil
  end

  it "shows the held run to admins, marked" do
    create(:triage_run, topic:, verdict: "confirmed_bug", held: "security")
    sign_in_as(admin)
    get topic_path(topic)
    expect(sidebar.at_css(".sidebar-line").text).to include("Confirmed bug")
    expect(sidebar.at_css(".triage-admin-mark").text).to eq("held: security")
  end

  describe "note card" do
    before do
      Triage::Setup.call!
      Classify::Setup.call!
      create(:global_tag, name: "needs-review")
    end

    it "links only the triage bot note" do
      Triage::BotNote.new(topic).write!(tags: %w[reproduced], text: "triage text")
      Classify::BotNote.new(topic).write!(%w[bug])
      NoteBuilder.new(author: create(:user)).create!(topic:, body: "people note @global #needs-review")
      get topic_path(topic)
      links = Nokogiri::HTML(response.body).css(".note-triage-link a")
      expect(links.map { |a| a["href"] }).to eq([ topic_path(topic, triage: "open") ])
      expect(response.body.scan("Triage details").size).to eq(1)
    end
  end
end
