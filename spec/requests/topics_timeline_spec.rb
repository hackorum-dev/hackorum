require "rails_helper"

RSpec.describe "Topic timeline", type: :request do
  def frame = Nokogiri::HTML(response.body).at_css("turbo-frame#topic-timeline-modal")

  it "lists a short thread without chapters, grouped by week" do
    topic = create(:topic)
    a = create(:alias, name: "Author One")
    first = create(:message, topic: topic, sender: a, created_at: Time.zone.parse("2026-10-03 10:00"))
    create(:message, topic: topic, sender: a, reply_to: first, created_at: Time.zone.parse("2026-10-04 10:00"), is_patch_submission: true)

    get timeline_topic_path(topic)

    expect(response).to have_http_status(:ok)
    expect(frame.css(".timeline-chapter-button")).to be_empty
    expect(frame.css(".timeline-row").size).to eq(2)
    expect(frame.text).to include("Week of")
    expect(frame.css(".timeline-row .timeline-tag-patch").size).to eq(1)
    expect(frame.css(".timeline-tag-reply")).to be_empty
  end

  it "splits a long thread into dated chapters and preselects the last" do
    topic = create(:topic)
    a = create(:alias)
    40.times { |i| create(:message, topic: topic, sender: a, created_at: Time.zone.parse("2022-05-01") + i.days) }
    30.times { |i| create(:message, topic: topic, sender: a, created_at: Time.zone.parse("2024-04-01") + i.hours) }

    get timeline_topic_path(topic)

    buttons = frame.css("[data-timeline-target=chapterButton]")
    expect(buttons.map { |b| b.at_css(".timeline-chapter-label").text }).to eq([ "May - Jun 2022", "Apr 2024" ])
    expect(frame.at_css("[data-controller=timeline]")["data-timeline-chapter-value"]).to eq("1")
    whole = frame.css(".timeline-chapter-whole")
    expect(whole.size).to eq(1)
    expect(whole.first.text).to include("Whole thread", "70 msgs")
    expect(frame.css(".timeline-chapters button").first["class"]).to include("timeline-chapter-whole")
  end

  it "renders people controls: All, None and per-person only buttons" do
    topic = create(:topic)
    a = create(:alias, name: "Ann Author")
    b = create(:alias, name: "Bob Builder")
    create(:message, topic: topic, sender: a)
    create(:message, topic: topic, sender: b)

    get timeline_topic_path(topic)

    expect(frame.css(".timeline-filter-head .timeline-link").map { |l| l.text.strip }).to eq(%w[All None])
    expect(frame.css(".timeline-person-only").size).to eq(2)
    expect(frame.css(".timeline-person-name").map(&:text)).to contain_exactly("Ann Author", "Bob Builder")
    expect(frame.at_css("[data-timeline-target=noPeople]").text).to include("Pick at least one person")
    expect(frame.css(".timeline-chapter-whole")).to be_empty
  end

  it "preselects one person" do
    topic = create(:topic)
    a = create(:alias)
    b = create(:alias)
    create(:message, topic: topic, sender: a)
    create(:message, topic: topic, sender: b)

    get timeline_topic_path(topic, person: b.person_id)

    checked = frame.css("input[data-timeline-target=person][checked]").map { |c| c["value"] }
    expect(checked).to eq([ b.person_id.to_s ])
  end

  it "inserts commits and folds busy days of a long thread" do
    topic = create(:topic)
    a = create(:alias)
    day = Time.zone.parse("2026-06-16 08:00")
    55.times { |i| create(:message, topic: topic, sender: a, created_at: day - (i + 1).days) }
    9.times { |i| create(:message, topic: topic, sender: a, created_at: day + i.minutes) }
    commit = create(:commit, subject: "Revert the thing", committed_at: day + 1.hour)
    create(:commit_topic, topic: topic, commit: commit)

    get timeline_topic_path(topic)

    expect(frame.css("details.timeline-day").size).to eq(1)
    expect(frame.at_css("details.timeline-day summary").text).to include("Tue 16 Jun 2026", "9 messages")
    expect(frame.at_css(".timeline-commit.is-revert").text).to include("Revert the thing")
  end

  it "does not fold a short thread" do
    topic = create(:topic)
    a = create(:alias)
    9.times { |i| create(:message, topic: topic, sender: a, created_at: Time.zone.parse("2026-06-16 08:00") + i.minutes) }

    get timeline_topic_path(topic)

    expect(frame.css("details.timeline-day")).to be_empty
    expect(frame.css(".timeline-row").size).to eq(9)
  end

  it "marks far replies only" do
    topic = create(:topic)
    a = create(:alias)
    root = create(:message, topic: topic, sender: a, created_at: 3.days.ago)
    create(:message, topic: topic, sender: a, reply_to: root, created_at: 2.days.ago)
    create(:message, topic: topic, sender: a, reply_to: root, created_at: 1.day.ago)

    get timeline_topic_path(topic)

    expect(frame.css(".timeline-tag-reply").map(&:text)).to eq([ "↳ #1" ])
  end

  it "flags only my own notes for the My notes filter" do
    topic = create(:topic)
    me = create(:user)
    mine = create(:message, topic: topic, created_at: 2.days.ago)
    theirs = create(:message, topic: topic, created_at: 1.day.ago)
    create(:note, topic: topic, message: mine, author: me)
    create(:note, topic: topic, message: theirs, global: true)
    sign_in_as(me)

    get timeline_topic_path(topic)

    rows = frame.css(".timeline-row").index_by { |r| r["href"] }
    expect(rows["#message-#{mine.id}"]["data-noted"]).to eq("1")
    expect(rows["#message-#{theirs.id}"]["data-noted"]).to be_nil
    expect(rows["#message-#{theirs.id}"].at_css(".timeline-tag-note")).to be_present
  end

  it "shows commits before the first message of a short thread, reverts as commits" do
    topic = create(:topic)
    create(:message, topic: topic, created_at: Time.zone.parse("2026-10-03 10:00"))
    commit = create(:commit, subject: "Revert early thing", committed_at: Time.zone.parse("2026-09-01 10:00"))
    create(:commit_topic, topic: topic, commit: commit)

    get timeline_topic_path(topic)

    row = frame.at_css(".timeline-commit.is-revert")
    expect(row.text).to include("Committed").and include("Revert early thing")
    expect(row.text).not_to include("Reverted")
  end

  describe "agentic reviews" do
    let(:topic) { create(:topic) }
    let(:author) { create(:alias) }
    let(:reviewer) { create(:agentic_reviewer, name: "autoreviewer") }
    let!(:patch) { create(:message, topic: topic, sender: author, is_patch_submission: true, created_at: Time.zone.parse("2026-12-03 17:32")) }
    let!(:later) { create(:message, topic: topic, sender: author, created_at: Time.zone.parse("2026-12-04 20:44")) }

    def review(**attrs)
      create(:agentic_review, { message: patch, agentic_reviewer: reviewer, reviewed_at: Time.zone.parse("2026-12-03 18:40"),
                                verdict: "Mechanism doubt", verdict_color: "red", color: "red",
                                counts: [ { "category" => "nit", "count" => 3, "color" => "gray" } ] }.merge(attrs))
    end

    it "places a review row between the patch and a later message" do
      review

      get timeline_topic_path(topic)

      entries = frame.css(".timeline-row, .timeline-commit")
      row = frame.at_css("a.timeline-commit.agentic-tl")
      expect(row["class"]).to include("agentic-tl-red")
      expect(row["data-timeline-target"]).to eq("review")
      expect(row["href"]).to eq("#agentic-reviews")
      expect(row["data-turbo"]).to eq("false")
      expect(row.at_css(".timeline-commit-icon i.fa-robot")).to be_present
      expect(row.at_css(".timeline-commit-verb").text).to eq("autoreviewer reviewed v1 (#1)")
      expect(row.at_css(".agentic-pill.agentic-red").text).to eq("Mechanism doubt")
      expect(row.at_css(".agentic-chip.agentic-gray").text).to include("3", "nit")
      expect(row.at_css(".timeline-time").text).to eq("Thu 3 Dec · 18:40")
      expect(row.text).not_to include("edited")
      expect(entries.map { |e| e["href"] }).to eq([ "#message-#{patch.id}", "#agentic-reviews", "#message-#{later.id}" ])
    end

    it "marks the patch row, header and filter" do
      review
      review(agentic_reviewer: create(:agentic_reviewer, name: "sentinel"), verdict: nil, verdict_color: nil, color: "gray")

      get timeline_topic_path(topic)

      patch_row = frame.at_css("a.timeline-row[href='#message-#{patch.id}']")
      expect(patch_row["data-reviewed"]).to eq("1")
      mini = patch_row.at_css(".timeline-tags .timeline-tag-patch + .agentic-mini")
      expect(mini["class"]).to include("agentic-red")
      expect(mini.text.strip).to eq("2")
      expect(mini.at_css("i.fa-robot")).to be_present
      expect(frame.at_css("a.timeline-row[href='#message-#{later.id}']")["data-reviewed"]).to be_nil
      expect(frame.at_css(".timeline-meta").text).to include("2 agentic reviews")
      chips = frame.css("[data-timeline-target=filterButton]").map { |b| b["data-timeline-filter-param"] }
      expect(chips.first(3)).to eq(%w[all patch review])
      expect(frame.at_css("[data-timeline-filter-param=review]").text).to eq("Agentic reviews")
    end

    it "shows a single review marker without count, and edited tag" do
      review(edited_at: Time.current)

      get timeline_topic_path(topic)

      expect(frame.at_css(".timeline-tag-patch + .agentic-mini").text.strip).to eq("")
      expect(frame.at_css(".agentic-tl").text).to include("edited")
      expect(frame.at_css(".timeline-meta").text).to include("1 agentic review")
    end

    it "has no review filter or meta without reviews" do
      get timeline_topic_path(topic)

      expect(frame.at_css("[data-timeline-filter-param=review]")).to be_nil
      expect(frame.at_css(".agentic-tl")).to be_nil
      expect(frame.at_css(".timeline-meta").text).not_to include("agentic")
      expect(frame.at_css("[data-reviewed]")).to be_nil
    end

    it "puts a review into the chapter of its patchset" do
      first = create(:topic)
      a = create(:alias)
      msgs = Array.new(40) { |i| create(:message, topic: first, sender: a, created_at: Time.zone.parse("2022-05-01") + i.days, is_patch_submission: i == 3) }
      30.times { |i| create(:message, topic: first, sender: a, created_at: Time.zone.parse("2024-04-01") + i.hours) }
      create(:agentic_review, message: msgs[3], agentic_reviewer: reviewer, reviewed_at: Time.zone.parse("2024-04-01 05:30"))

      get timeline_topic_path(first)

      sections = frame.css("section[data-timeline-target=chapter]")
      expect(sections.size).to eq(2)
      expect(sections[0].css(".agentic-tl").size).to eq(1)
      expect(sections[1].css(".agentic-tl")).to be_empty
      expect(sections[0].at_css(".agentic-tl .timeline-commit-verb").text).to eq("autoreviewer reviewed v1 (#4)")
    end
  end

  it "redirects a merged topic to the target timeline" do
    target = create(:topic)
    merged = create(:topic)
    merged.update!(merged_into_topic: target)

    get timeline_topic_path(merged, person: 5)

    expect(response).to redirect_to(timeline_topic_path(target, person: 5))
  end
end
