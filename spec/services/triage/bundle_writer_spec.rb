require "rails_helper"
require "tmpdir"

RSpec.describe Triage::BundleWriter do
  around { |ex| Dir.mktmpdir { |d| @dir = d; ex.run } }

  let(:topic) { create(:topic, title: "BUG #1: crash in foo_bar_baz") }

  def b64(text) = Base64.strict_encode64(text)
  def path(*parts) = File.join(@dir, *parts)
  def json(*parts) = JSON.parse(File.read(path(*parts)))
  def write(previous: nil) = described_class.new(topic: topic.reload, previous:).write(@dir)

  it "writes the thread as files" do
    m1 = create(:message, topic:, body: "It crashes.\n> quoted\nERROR:  could not open relation with OID 123", created_at: 2.days.ago)
    create(:attachment, message: m1, file_name: "../re pro.sql", body: b64("select 1;"))
    create(:attachment, message: m1, file_name: "big.log", body: b64("x" * 1_000_001))
    m2 = create(:message, topic:, body: "y" * 61_000, created_at: 1.day.ago)
    index = write
    expect(index).to include("message_count" => 2, "through_message_id" => m2.id)
    first = File.read(path("messages", "001-#{m1.id}.md"))
    expect(first).to include("It crashes.").and include("ERROR:  could not open relation")
    expect(first).not_to include("quoted")
    expect(File.read(path("messages", "002-#{m2.id}.md"))).to include("[... cut 1000 chars]")
    expect(Dir.children(path("attachments"))).to eq([ "001-_re_pro.sql" ])
    expect(File.binread(path("attachments", "001-_re_pro.sql"))).to eq("select 1;")
    expect(json("topic.json")).to include("id" => topic.id, "skipped_attachments" => [ "big.log" ], "message_count" => 2,
                                          "patch_submissions" => 0, "classification" => [])
    expect(File.read(path("README.md"))).to include(topic.id.to_s).and include("crash in foo_bar_baz")
    expect(json("result.schema.json")).to include("type" => "object")
    expect(json("index.json")).to eq(index)
  end

  it "fills only the known placeholders of the prompt" do
    prompt = File.join(@dir, "prompt.md")
    File.write(prompt, "topic {{topic_id}}: {{title}}, keep {{other}} and {{ title }}")
    stub_const("#{described_class}::PROMPT_PATH", prompt)
    topic.update!(title: "{{topic_id}}")
    bundle = File.join(@dir, "bundle")
    described_class.new(topic: topic.reload).write(bundle)
    expect(File.read(File.join(bundle, "README.md"))).to eq("topic #{topic.id}: {{topic_id}}, keep {{other}} and {{ title }}")
  end

  it "writes message headers" do
    person = create(:person)
    m = create(:message, topic:, body: "hi", message_id: "abc@example.org", sender_person: person, created_at: Time.utc(2026, 1, 2, 3, 4, 5))
    ContributorMembership.create!(person:, contributor_type: "committer")
    write
    text = File.read(path("messages", "001-#{m.id}.md"))
    expect(text).to start_with("From: #{m.sender_display_alias.name}\nDate: 2026-01-02T03:04:05Z\nMessage-ID: abc@example.org\nFlags: committer\n\nhi")
  end

  it "never writes outside the bundle directory" do
    m = create(:message, topic:)
    create(:attachment, message: m, file_name: "../../escape.sh", body: b64("x"))
    create(:attachment, message: m, file_name: "/abs/path", body: b64("x"))
    write
    expect(Dir.glob(File.join(File.dirname(@dir), "escape*"))).to be_empty
    expect(Dir.children(path("attachments")).all? { |n| n.match?(/\A001-[A-Za-z0-9._-]+\z/) }).to be(true)
  end

  it "numbers attachments with the same name" do
    m = create(:message, topic:)
    create(:attachment, message: m, file_name: "a.sql", body: b64("1"))
    create(:attachment, message: m, file_name: "a.sql", body: b64("2"))
    create(:attachment, message: m, file_name: "a.sql", body: b64("3"))
    create(:attachment, message: m, file_name: "b", body: b64("1"))
    create(:attachment, message: m, file_name: "b", body: b64("2"))
    write
    expect(Dir.children(path("attachments"))).to contain_exactly("001-a.sql", "001-a-2.sql", "001-a-3.sql", "001-b", "001-b-2")
  end

  it "names attachments without a usable name attachment" do
    m = create(:message, topic:)
    create(:attachment, message: m, file_name: "...", body: b64("1"))
    create(:attachment, message: m, file_name: "", body: b64("2"))
    write
    expect(Dir.children(path("attachments"))).to contain_exactly("001-attachment", "001-attachment-2")
  end

  it "creates the attachments directory and survives a thread without messages" do
    index = write
    expect(index).to eq("message_count" => 0, "through_message_id" => nil, "candidate_topic_ids" => [])
    expect(Dir.children(path("attachments"))).to eq([])
    expect(json("topic.json")).to include("first_at" => nil, "last_at" => nil)
  end

  it "writes links" do
    other = create(:topic, title: "other thread")
    create(:message, topic:)
    create(:topic_link, topic:, other_topic: other, kind: "mention", direction: "out", ref: topic.messages.first)
    create(:patch_branch, topic:, message: topic.messages.first, branch_name: "cf/1")
    write
    links = json("links.json")
    expect(links["linked"]).to eq([ { "topic_id" => other.id, "title" => "other thread", "kind" => "mention", "direction" => "out" } ])
    expect(links["patch_branches"]).to eq([ "cf/1" ])
    expect(links["commitfest"]).to eq([])
  end

  it "adds the candidates with their tests" do
    create(:message, topic:, body: "ERROR:  could not open relation with OID 123 while scanning")
    other = create(:topic, title: "relation open failure")
    create(:message, topic: other, body: "ERROR:  could not open relation with OID 999 while scanning")
    run = create(:triage_run, topic: other, verdict: "confirmed_bug", repro_status: "reproduced", impact: "high", has_test: true,
                              result: triage_result("summary" => "Fails on 17."))
    create(:triage_file, triage_run: run, name: "test.patch", kind: "test_patch", body: "PATCH")
    create(:triage_file, triage_run: run, name: "test.json", kind: "manifest", body: "{}")
    create(:triage_file, triage_run: run, name: "other.txt", kind: "log", body: "no")
    create(:triage_check, triage_run: run, topic: other, outcome: "fail", signature: { "checks" => [ "x" ], "crash" => "assert: a" })
    create(:triage_commit, triage_run: run, topic: other, role: "fix", sha: "f" * 40)
    index = write
    expect(index["candidate_topic_ids"]).to eq([ other.id ])
    entry = json("candidates.json").sole
    expect(entry).to include("topic_id" => other.id, "verdict" => "confirmed_bug", "summary" => "Fails on 17.", "has_test" => true,
                             "affected_versions" => [ "17" ], "introduced" => nil)
    expect(entry["signatures"]).to eq([ { "checks" => [ "x" ], "crash" => "assert: a" } ])
    expect(entry["fix_commits"]).to eq([ { "sha" => "f" * 40, "version" => "master", "found_by" => "agent" } ])
    expect(File.read(path("candidates", other.id.to_s, "test.patch"))).to eq("PATCH")
    expect(Dir.children(path("candidates", other.id.to_s))).to contain_exactly("test.patch", "test.json")
  end

  context "with a candidate that reuses a test" do
    let(:owner) { create(:topic, title: "owner thread") }
    let(:reuser) { create(:topic, title: "BUG #1: crash in foo_bar_baz again") }

    before do
      create(:message, topic:, body: "x")
      create(:message, topic: owner, body: "x")
      create(:message, topic: reuser, body: "x")
      run = create(:triage_run, topic: owner, verdict: "confirmed_bug", has_test: true, result: triage_result)
      create(:triage_file, triage_run: run, name: "test.patch", kind: "test_patch", body: "OWNED")
      create(:triage_run, topic: reuser, verdict: "confirmed_bug", has_test: true, test_topic_id: owner.id, result: triage_result)
    end

    it "takes the files from the owner" do
      write
      expect(File.read(path("candidates", reuser.id.to_s, "test.patch"))).to eq("OWNED")
      expect(json("candidates.json").find { |e| e["topic_id"] == reuser.id }).to include("has_test" => true, "test_topic_id" => owner.id)
    end

    it "writes nothing when the owner is held" do
      create(:triage_hold, topic: owner)
      write
      expect(File.exist?(path("candidates", reuser.id.to_s))).to be(false)
      expect(json("candidates.json").find { |e| e["topic_id"] == reuser.id }).to include("has_test" => false)
    end
  end

  it "marks a candidate without stored test files as having no test" do
    create(:message, topic:, body: "x")
    other = create(:topic, title: "BUG #1: crash in foo_bar_baz too")
    create(:message, topic: other, body: "x")
    create(:triage_run, topic: other, verdict: "confirmed_bug", has_test: true, result: triage_result)
    write
    expect(json("candidates.json").sole).to include("topic_id" => other.id, "has_test" => false)
    expect(File.exist?(path("candidates", other.id.to_s))).to be(false)
  end

  it "adds the previous run on a requeue" do
    create(:message, topic:)
    prev = create(:triage_run, topic:, result: triage_result)
    create(:triage_file, triage_run: prev, name: "test.patch", kind: "test_patch", body: "OLD\xFF".b)
    create(:triage_file, triage_run: prev, name: "logs/17-debug.txt", kind: "log", body: "LOG")
    ([ "../../evil", "result.json/x", "checks.json", "logs/../x.txt", "logs/a/b.txt" ]).each do |name|
      create(:triage_file, triage_run: prev, name:, kind: "log", body: "EVIL")
    end
    create(:triage_file, triage_run: prev, name: "points.json", kind: "proof", body: "{}")
    create(:triage_check, triage_run: prev, topic:, outcome: "pass", version: "17", flavor: "debug", sha: "a" * 40)
    write(previous: prev)
    expect(File.binread(path("previous", "test.patch"))).to eq("OLD\xFF".b)
    expect(File.read(path("previous", "logs", "17-debug.txt"))).to eq("LOG")
    expect(json("previous", "result.json")).to include("verdict" => "confirmed_bug")
    expect(json("previous", "checks.json")).to eq([ { "version" => "17", "flavor" => "debug", "sha" => "a" * 40, "outcome" => "pass",
                                                      "signature" => nil, "at_commit" => false } ])
    expect(File.read(path("previous", "points.json"))).to eq("{}")
    expect(Dir.children(path("previous"))).to contain_exactly("test.patch", "logs", "points.json", "result.json", "checks.json")
    expect(Dir.children(path("previous", "logs"))).to eq([ "17-debug.txt" ])
    expect(Dir.glob(File.join(File.dirname(@dir), "evil*"))).to be_empty
    expect(Dir.glob(File.join(@dir, "**", "evil*"))).to be_empty
  end

  it "changes the prompt version with the schema" do
    expect(described_class.prompt_version).to match(/\A\h{12}\z/)
  end
end
