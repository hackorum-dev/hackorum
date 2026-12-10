require "rails_helper"

RSpec.describe Triage::Candidates do
  def thread(title:, body: "x")
    create(:topic, title:).tap { |topic| create(:message, topic:, body:) }
  end

  def triaged_thread(title:, body: "x", **run_attrs)
    thread(title:, body:).tap do |topic|
      create(:triage_run, { topic:, verdict: "confirmed_bug" }.merge(run_attrs))
    end
  end

  describe ".error_phrases" do
    it "takes the longest piece around quoted names and digits" do
      body = "ERROR:  right sibling's left-link doesn't match in index \"t_idx\"\npsql:a.sql:3: FATAL:  could not open file \"base/1\" for block 12\n> ERROR:  quoted reply line here"
      expect(described_class.error_phrases(body)).to eq([ "right sibling's left-link doesn't match in index", "could not open file" ])
    end

    it "yields nothing for a quoted name and digits only" do
      expect(described_class.error_phrases("ERROR:  \"some_relation_name\" 12345 \"another_name\"")).to eq([])
    end

    it "keeps at most 3 distinct phrases of at most 120 characters" do
      lines = (1..5).map { |i| "ERROR:  something went wrong here #{'x' * i}" }
      expect(described_class.error_phrases(lines.first + "\n" + lines.first + "\n" + lines.drop(1).join("\n")).size).to eq(3)
      expect(described_class.error_phrases("PANIC:  #{'word ' * 60}").first.size).to eq(120)
    end
  end

  describe ".identifiers" do
    it "keeps distinct long snake_case words, title first, at most 5" do
      title = "bt_index_parent_check and short_a"
      body = "bt_index_parent_check again, pg_stat_statements, a_b_c_d_e_f_g_h, one_two_three, four_five_six, seven_eight, nine_ten_eleven"
      expect(described_class.identifiers(title, body)).to eq(%w[bt_index_parent_check pg_stat_statements a_b_c_d_e_f_g_h one_two_three four_five_six])
    end
  end

  it "finds threads by error text, link, title and identifier, best first" do
    me = thread(title: "BUG #19930: amcheck reports corruption after PITR",
                body: "Got this:\nERROR:  right sibling's left-link doesn't match in index \"t_idx\"\nin bt_index_parent_check")
    by_error = triaged_thread(title: "amcheck false positive", body: "ERROR:  right sibling's left-link doesn't match in index \"foo\"\nfrom bt_index_parent_check")
    linked = triaged_thread(title: "unrelated title")
    create(:topic_link, topic: me, other_topic: linked, kind: "mention")
    by_ident = triaged_thread(title: "something else", body: "bt_index_parent_check is slow")
    triaged_thread(title: "completely different", body: "nothing")
    got = described_class.new(me).call
    expect(got.map(&:topic)).to eq([ by_error, linked, by_ident ])
    expect(got.first.why).to include("error text", "identifier bt_index_parent_check")
    expect(got.map(&:score)).to eq([ 4, 3, 1 ])
    expect(got.last.why).to eq([ "identifier bt_index_parent_check" ])
    expect(got.first.run).to eq(TriageRun.current(by_error.id))
  end

  it "leaves out held threads, multi-report threads, untriaged threads and itself" do
    me = thread(title: "pg_trgm GiST index misses rows", body: "x")
    held = triaged_thread(title: "pg_trgm GiST index misses rows at threshold")
    create(:triage_hold, topic: held)
    triaged_thread(title: "pg_trgm GiST index misses rows, a list", verdict: "multi_report")
    thread(title: "pg_trgm GiST index misses rows again", body: "x")
    ok = triaged_thread(title: "pg_trgm GiST index misses some rows")
    expect(described_class.new(me).call.map(&:topic)).to eq([ ok ])
  end

  it "leaves out a thread whose newest run is multi_report" do
    me = thread(title: "pg_trgm GiST index misses rows")
    old = triaged_thread(title: "pg_trgm GiST index misses some rows", created_at: 2.days.ago)
    create(:triage_run, topic: old, verdict: "multi_report", created_at: 1.day.ago)
    expect(described_class.new(me).call).to eq([])
  end

  it "includes a thread whose hold was decided, and leaves out merged topics" do
    me = thread(title: "pg_trgm GiST index misses rows")
    cleared = triaged_thread(title: "pg_trgm GiST index misses some rows")
    create(:triage_hold, topic: cleared, decided_at: Time.current, decision: "cleared")
    merged = triaged_thread(title: "pg_trgm GiST index misses rows too")
    merged.update_columns(merged_into_topic_id: cleared.id)
    expect(described_class.new(me).call.map(&:topic)).to eq([ cleared ])
  end

  it "caps the list" do
    me = thread(title: "pg_rewind fails with no rewind required", body: "x")
    25.times { |i| triaged_thread(title: "pg_rewind fails with no rewind required #{i}") }
    expect(described_class.new(me).call.size).to eq(20)
    expect(described_class.new(me, limit: 3).call.size).to eq(3)
  end

  it "breaks score ties by newest topic" do
    me = thread(title: "pg_rewind fails with no rewind required")
    a = triaged_thread(title: "pg_rewind fails with no rewind required")
    b = triaged_thread(title: "pg_rewind fails with no rewind required")
    expect(described_class.new(me).call.map(&:topic)).to eq([ b, a ])
  end

  it "matches titles with a question mark" do
    me = thread(title: "Bug? pg_rewind produces unusable database")
    other = triaged_thread(title: "Bug? pg_rewind produces unusable database again")
    expect(described_class.new(me).call.map(&:topic)).to eq([ other ])
  end

  it "matches the bug number as a whole number" do
    me = thread(title: "BUG #1993: planner crash")
    same = triaged_thread(title: "Re: BUG #1993: something else entirely")
    triaged_thread(title: "BUG #19930: other thing entirely")
    got = described_class.new(me).call
    expect(got.map(&:topic)).to eq([ same ])
    expect(got.first.why).to eq([ "same bug number" ])
    expect(got.first.score).to eq(3)
  end

  it "links in either column order, once" do
    me = thread(title: "my own odd title")
    a = triaged_thread(title: "first unrelated words")
    b = triaged_thread(title: "second different text")
    create(:topic_link, topic: a, other_topic: me)
    create(:topic_link, topic: me, other_topic: a, kind: "mention")
    create(:topic_link, topic: me, other_topic: b)
    got = described_class.new(me).call
    expect(got.map(&:topic)).to eq([ b, a ])
    expect(got.map(&:score)).to eq([ 3, 3 ])
    expect(got.map(&:why)).to eq([ [ "linked" ], [ "linked" ] ])
  end

  it "scores the same feature group" do
    me = thread(title: "my own odd title")
    group = create(:feature_group)
    create(:feature_group_topic, feature_group: group, topic: me)
    mate = triaged_thread(title: "first unrelated words")
    create(:feature_group_topic, feature_group: group, topic: mate)
    triaged_thread(title: "second different text")
    got = described_class.new(me).call
    expect(got.map(&:topic)).to eq([ mate ])
    expect(got.first.score).to eq(1)
    expect(got.first.why).to eq([ "same feature" ])
  end

  it "skips same feature candidates when the thread is on an area" do
    me = thread(title: "my own odd title")
    area = create(:feature_group, area: true)
    create(:feature_group_topic, feature_group: area, topic: me)
    mate = triaged_thread(title: "first unrelated words")
    create(:feature_group_topic, feature_group: area, topic: mate)
    expect(described_class.new(me).call).to be_empty
  end

  it "scores same child group" do
    me = thread(title: "my own odd title")
    child = create(:feature_group, parent: create(:feature_group, area: true))
    create(:feature_group_topic, feature_group: child, topic: me)
    mate = triaged_thread(title: "first unrelated words")
    create(:feature_group_topic, feature_group: child, topic: mate)
    expect(described_class.new(me).call.map(&:topic)).to eq([ mate ])
  end

  it "scores similar titles" do
    me = thread(title: "pg_rewind fails with no rewind required")
    other = triaged_thread(title: "pg_rewind fails with no rewind needed")
    got = described_class.new(me).call
    expect(got.map(&:topic)).to eq([ other ])
    expect(got.first.why).to eq([ "similar title" ])
    expect(got.first.score).to be_between(0.7, 2.0)
  end

  it "survives hostile text" do
    nasty = "ERROR:  %_ 'x'); DROP TABLE topics; -- \"q\" #{'a' * 10_000}\nbad_identifier_name'); DROP TABLE topics;--"
    me = thread(title: "BUG #1: %' OR 1=1; -- \"quoted\"", body: nasty)
    other = triaged_thread(title: "ordinary words", body: "nothing to see")
    expect(described_class.new(me).call).to eq([])
    expect(Topic.where(id: other.id)).to exist
  end
end
