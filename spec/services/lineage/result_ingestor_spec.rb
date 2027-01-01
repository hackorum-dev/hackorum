require "rails_helper"

RSpec.describe Lineage::ResultIngestor do
  let(:topic) { create(:topic) }
  let(:m1) { create(:message, topic: topic, is_patch_submission: true, created_at: 2.days.ago) }
  let(:m2) { create(:message, topic: topic, is_patch_submission: true, created_at: 1.day.ago) }
  let(:commit) { landed }
  let(:run) { create(:patchset_run, topic: topic, status: "running", started_at: 1.minute.ago, finished_at: nil) }
  let(:index) do
    { "patchsets" => [ { "message_id" => m1.id }, { "message_id" => m2.id } ],
      "candidates" => [ { "sha" => commit.sha } ] }
  end

  def landed(**attrs) = create(:commit, committed_at: 1.hour.ago, **attrs)

  def answer(verdict: "as_is", confidence: 0.9, sha: commit.sha, lineage: nil)
    { "lineage" => lineage || [
        { "message_id" => m1.id, "parent_message_id" => nil, "step_kind" => "new_series", "confidence" => 0.95, "reason" => "first" },
        { "message_id" => m2.id, "parent_message_id" => m1.id, "step_kind" => "rebase", "confidence" => 0.8, "reason" => "same hunks" } ],
      "verdicts" => [ { "sha" => sha, "verdict" => verdict, "source_message_id" => m2.id, "confidence" => confidence, "evidence" => "e" } ],
      "story" => [ "v1 then v2", "then commit" ] }
  end

  def ingest(data, **opts)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "result.json")
      File.write(path, JSON.dump(data))
      described_class.new(run: run, index: index, **opts).call(path)
    end
  end

  it "writes rows, story, links above threshold, refreshes aggregates" do
    ingest(answer)
    expect(topic.reload.commit_count).to eq(1)
    expect(topic.last_commit_at).to be_within(1.second).of(commit.committed_at)
    expect(run.reload.status).to eq("done")
    expect(run.story).to eq("v1 then v2\nthen commit")
    expect(run.lineages.count).to eq(2)
    expect(run.lineages.find_by(message_id: m2.id).parent_message_id).to eq(m1.id)
    expect(run.verdicts.first.verdict).to eq("as_is")
    link = CommitTopic.find_by(commit_id: commit.id, topic_id: topic.id)
    expect(link.source).to eq("llm")
    expect(link.confidence).to eq(0.9)
  end

  it "does not link below threshold and removes a stale llm link" do
    create(:commit_topic, commit: commit, topic: topic, source: "llm", confidence: 0.9)
    Topic.refresh_commit_aggregates!([ topic.id ])
    ingest(answer(confidence: 0.5))
    expect(CommitTopic.where(commit_id: commit.id, topic_id: topic.id)).to be_empty
    expect(topic.reload.commit_count).to eq(0)
    expect(topic.last_commit_at).to be_nil
  end

  it "leaves trailer links alone" do
    create(:commit_topic, commit: commit, topic: topic)
    ingest(answer(verdict: "as_is", confidence: 0.9))
    rows = CommitTopic.where(commit_id: commit.id, topic_id: topic.id)
    expect(rows.count).to eq(1)
    expect(rows.first.source).to eq("trailer")
    expect(rows.first.confidence).to be_nil
  end

  it "replaces rows when re-ingesting the same run" do
    2.times { ingest(answer) }
    expect(run.lineages.count).to eq(2)
    expect(run.verdicts.count).to eq(1)
  end

  it "removes a stale llm link for a commit outside the index" do
    other = landed
    create(:commit_topic, commit: other, topic: topic, source: "llm", confidence: 0.9)
    ingest(answer)
    expect(CommitTopic.where(commit_id: other.id)).to be_empty
  end

  it "keeps backport llm links with a committed canonical and drops them with a rejected one" do
    backport = landed(cherry_picked_from_sha: commit.sha)
    index["candidates"][0]["backports"] = [ backport.sha ]
    create(:commit_topic, commit: commit, topic: topic, source: "llm", confidence: 0.9)
    create(:commit_topic, commit: backport, topic: topic, source: "llm", confidence: 0.9)
    ingest(answer)
    expect(CommitTopic.llm.where(topic_id: topic.id).pluck(:commit_id)).to match_array([ commit.id, backport.id ])
    ingest(answer(verdict: "not_this_thread"))
    expect(CommitTopic.llm.where(topic_id: topic.id)).to be_empty
  end

  it "links the canonical only, never its backports" do
    backport = landed(cherry_picked_from_sha: commit.sha)
    index["candidates"][0]["backports"] = [ backport.sha ]
    ingest(answer)
    expect(CommitTopic.llm.where(topic_id: topic.id).pluck(:commit_id)).to eq([ commit.id ])
  end

  describe "author attribution" do
    def llm_authors(c = commit) = CommitPerson.llm.where(commit_id: c.id, role: "author")

    it "credits the source patchset sender as author with the verdict confidence" do
      ingest(answer(verdict: "modified", confidence: 0.85).tap { |d| d["verdicts"][0]["change_level"] = "light" })
      row = llm_authors.sole
      expect(row).to have_attributes(person_id: m2.sender_person_id, raw_name: m2.sender.name,
                                     raw_email: m2.sender.email, confidence: 0.85)
    end

    it "credits extras too and skips backports" do
      found = landed
      backport = landed(cherry_picked_from_sha: commit.sha)
      index["candidates"][0]["backports"] = [ backport.sha ]
      ingest(answer.merge("extra_commits" => [ extra(found.sha) ]))
      expect(llm_authors(found).count).to eq(1)
      expect(llm_authors(backport)).to be_empty
    end

    it "skips a commit with a parsed author" do
      create(:commit_person, commit: commit, role: "author", source: "parsed")
      ingest(answer)
      expect(llm_authors).to be_empty
      expect(CommitPerson.parsed.where(commit_id: commit.id).count).to eq(1)
    end

    it "replaces its rows on re-ingest" do
      ingest(answer)
      ingest(answer(confidence: 0.95))
      expect(llm_authors.pluck(:confidence)).to eq([ 0.95 ])
      ingest(answer(confidence: 0.5))
      expect(llm_authors).to be_empty
    end

    it "drops the row of a commit an earlier run linked and this one left out" do
      other = landed
      create(:commit_topic, commit: other, topic: topic, source: "llm", confidence: 0.9)
      create(:commit_person, commit: other, role: "author", source: "llm", confidence: 0.9)
      ingest(answer)
      expect(llm_authors(other)).to be_empty
      expect(llm_authors.count).to eq(1)
    end

    def authored(author_name: nil, author_message_id: nil)
      answer(verdict: "modified", confidence: 0.85).tap do |d|
        d["verdicts"][0].merge!("change_level" => "light", "author_name" => author_name, "author_message_id" => author_message_id)
      end
    end

    it "prefers the sender of author_message_id over the patchset sender" do
      reply = create(:message, topic: topic, created_at: 12.hours.ago)
      ingest(authored(author_name: "Someone", author_message_id: reply.id))
      expect(llm_authors.sole).to have_attributes(person_id: reply.sender_person_id, raw_name: reply.sender.name,
                                                  raw_email: reply.sender.email, confidence: 0.85)
      expect(run.reload.verdicts.first).to have_attributes(author_name: "Someone", author_message_id: reply.id)
    end

    it "names a sender who came as Noname or a bare address by their default alias" do
      person = create(:person)
      real = create(:alias, person: person, name: "Dagfinn Ilmari", email: "ilmari@example.org")
      person.update!(default_alias: real)
      reply = create(:message, topic: topic, created_at: 12.hours.ago,
                               sender_alias: create(:alias, person: person, name: "Noname", email: "ilmari@example.org"))
      ingest(authored(author_message_id: reply.id))
      expect(llm_authors.sole).to have_attributes(person_id: person.id, raw_name: "Dagfinn Ilmari", raw_email: "ilmari@example.org")
    end

    it "resolves a bare author_name among the topic senders, case-insensitively" do
      carol = create(:alias, name: "Carol Contributor", email: "carol@example.org")
      create(:message, topic: topic, sender_alias: carol, created_at: 12.hours.ago)
      ingest(authored(author_name: " carol contributor "))
      expect(llm_authors.sole).to have_attributes(person_id: carol.person_id, raw_name: "Carol Contributor",
                                                  raw_email: "carol@example.org")
      expect(run.reload.verdicts.first.author_name).to eq("carol contributor")
    end

    it "resolves a name that only matches the sender's display alias" do
      person = create(:person)
      display = create(:alias, :with_sent_messages, person: person, name: "Tom Lane", email: "tgl@example.org")
      raw = create(:alias, person: person, name: "Tom Lane (PostgreSQL)")
      create(:message, topic: topic, sender_alias: raw, created_at: 12.hours.ago)
      ingest(authored(author_name: "Tom Lane"))
      expect(llm_authors.sole).to have_attributes(person_id: person.id, raw_name: "Tom Lane", raw_email: display.email)
    end

    it "writes the raw name with no person when the name matches nobody or several people" do
      ingest(authored(author_name: "Dan Drifter"))
      expect(llm_authors.sole).to have_attributes(person_id: nil, raw_name: "Dan Drifter", raw_email: nil)

      2.times { create(:message, topic: topic, sender_alias: create(:alias, name: "Twin Name")) }
      ingest(authored(author_name: "Twin Name"))
      expect(llm_authors.sole).to have_attributes(person_id: nil, raw_name: "Twin Name", raw_email: nil)
    end

    it "falls back to the patchset sender when both author fields are null" do
      ingest(authored)
      expect(llm_authors.sole).to have_attributes(person_id: m2.sender_person_id, raw_name: m2.sender.name)
      expect(run.reload.verdicts.first).to have_attributes(author_name: nil, author_message_id: nil)
    end

    it "rejects an author_message_id outside the topic and a blank author_name" do
      stranger = create(:message)
      expect { ingest(authored(author_message_id: stranger.id)) }.to raise_error(described_class::Error, /unknown author_message_id/)
      run.update!(status: "running", error: nil)
      expect { ingest(authored(author_name: " ")) }.to raise_error(described_class::Error, /bad author_name/)
      expect(run.reload.status).to eq("failed")
      expect(llm_authors).to be_empty
    end

    it "writes nothing below threshold, for an unnamed from_discussion, or without linking" do
      ingest(answer(confidence: 0.7))
      expect(llm_authors).to be_empty

      data = answer(verdict: "from_discussion")
      data["verdicts"][0]["source_message_id"] = nil
      ingest(data)
      expect(llm_authors).to be_empty

      ingest(answer, link: false)
      expect(llm_authors).to be_empty
    end

    it "credits co_authors next to the author, once per person" do
      reply = create(:message, topic: topic, sender: create(:alias), created_at: 12.hours.ago)
      carol = create(:alias, name: "Carol Contributor", email: "carol@example.org")
      create(:message, topic: topic, sender_alias: carol, created_at: 13.hours.ago)
      data = authored
      data["verdicts"][0]["co_authors"] = [ { "name" => "Whoever", "message_id" => reply.id }, { "name" => " carol contributor ", "message_id" => nil },
                                            { "name" => m2.sender.name, "message_id" => m2.id }, { "name" => "Dan Drifter", "message_id" => nil } ]
      ingest(data)
      rows = CommitPerson.llm.where(commit_id: commit.id).order(:id)
      expect(rows.pluck(:role, :person_id, :raw_name)).to eq(
        [ [ "author", m2.sender_person_id, m2.sender.name ], [ "co_author", reply.sender_person_id, reply.sender.name ],
          [ "co_author", carol.person_id, "Carol Contributor" ], [ "co_author", nil, "Dan Drifter" ] ])
      expect(run.reload.verdicts.first.co_authors.first).to eq("name" => "Whoever", "message_id" => reply.id)
    end

    it "rejects a co_author outside the topic or without a name" do
      stranger = create(:message)
      data = authored.tap { |d| d["verdicts"][0]["co_authors"] = [ { "name" => "X", "message_id" => stranger.id } ] }
      expect { ingest(data) }.to raise_error(described_class::Error, /unknown co_author message_id/)
      run.update!(status: "running", error: nil)
      data["verdicts"][0]["co_authors"] = [ { "name" => " ", "message_id" => nil } ]
      expect { ingest(data) }.to raise_error(described_class::Error, /bad co_author/)
    end

    it "credits a from_discussion commit to the author the model named" do
      reply = create(:message, topic: topic, created_at: 12.hours.ago)
      data = answer(verdict: "from_discussion")
      data["verdicts"][0].merge!("source_message_id" => nil, "author_message_id" => reply.id)
      ingest(data)
      expect(llm_authors.sole).to have_attributes(person_id: reply.sender_person_id, raw_name: reply.sender.name, confidence: 0.9)

      data["verdicts"][0].merge!("author_message_id" => nil, "author_name" => "Dan Drifter")
      ingest(data)
      expect(llm_authors.sole).to have_attributes(person_id: nil, raw_name: "Dan Drifter")
    end
  end

  it "fails the run on malformed payloads" do
    base = answer["lineage"]
    bad = {
      "non-hash entry" => [ 1 ],
      "duplicate id" => [ base[0], base[0], base[1] ],
      "unknown parent" => [ base[0], base[1].merge("parent_message_id" => 0) ],
      "self parent" => [ base[0], base[1].merge("parent_message_id" => m2.id) ],
      "bad step_kind" => [ base[0], base[1].merge("step_kind" => "bogus") ],
      "bad confidence" => [ base[0], base[1].merge("confidence" => 1.5) ]
    }
    bad.each do |name, lineage|
      run.update!(status: "running", error: nil)
      expect { ingest(answer(lineage: lineage)) }.to raise_error(described_class::Error), name
      expect(run.reload.status).to eq("failed"), name
      expect(run.lineages.count).to eq(0), name
    end
  end

  it "rejects missing and non-json result files" do
    obj = described_class.new(run: run, index: index)
    expect { obj.call("/nonexistent/result.json") }.to raise_error(described_class::Error, /missing/)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "r.json")
      File.write(path, "not json")
      expect { obj.call(path) }.to raise_error(described_class::Error, /not JSON/)
    end
  end

  it "rejects unknown shas and writes nothing" do
    expect { ingest(answer(sha: "f" * 40)) }.to raise_error(described_class::Error, /unknown sha/)
    expect(run.reload.status).to eq("failed")
    expect(run.error).to include("unknown sha")
    expect(run.lineages.count).to eq(0)
  end

  it "skips linking when asked" do
    ingest(answer, link: false)
    expect(CommitTopic.where(topic_id: topic.id)).to be_empty
    expect(run.reload.status).to eq("done")
  end

  def extra(sha, verdict: "modified", source: m2.id, confidence: 0.9, change_level: "light")
    { "sha" => sha, "verdict" => verdict, "source_message_id" => source, "confidence" => confidence, "evidence" => "git log",
      "change_level" => change_level }
  end

  it "writes extra commits as extra rows and links them" do
    found = landed
    ingest(answer.merge("extra_commits" => [ extra(found.sha) ]))
    expect(run.reload.status).to eq("done")
    expect(run.error).to be_nil
    rows = run.verdicts.index_by(&:commit_id)
    expect(rows[commit.id].extra).to be(false)
    expect(rows[found.id].extra).to be(true)
    expect(rows[found.id].verdict).to eq("modified")
    link = CommitTopic.find_by(commit_id: found.id, topic_id: topic.id)
    expect(link.source).to eq("llm")
    expect(link.confidence).to eq(0.9)
  end

  it "keeps an llm link for an extra commit across re-ingest" do
    found = landed
    create(:commit_topic, commit: found, topic: topic, source: "llm", confidence: 0.9)
    ingest(answer.merge("extra_commits" => [ extra(found.sha) ]))
    expect(CommitTopic.where(commit_id: found.id, topic_id: topic.id).count).to eq(1)
  end

  it "drops an extra sha missing from the commits table and notes it" do
    missing = "e" * 40
    ingest(answer.merge("extra_commits" => [ extra(missing) ]))
    expect(run.reload.status).to eq("done")
    expect(run.error).to eq("extra commit not in commits table: #{missing}")
    expect(run.verdicts.count).to eq(1)
    expect(CommitTopic.llm.where(commit_id: commit.id, topic_id: topic.id).count).to eq(1)
  end

  it "ignores an extra that duplicates a candidate and dedupes extras" do
    found = landed
    extras = [ extra(commit.sha, verdict: "partial"), extra(found.sha), extra(found.sha, verdict: "partial") ]
    ingest(answer.merge("extra_commits" => extras))
    expect(run.reload.verdicts.count).to eq(2)
    expect(run.verdicts.find_by(commit_id: commit.id)).to have_attributes(verdict: "as_is", extra: false)
    expect(run.verdicts.find_by(commit_id: found.id)).to have_attributes(verdict: "modified", extra: true)
  end

  it "links a from_discussion candidate with no source" do
    data = answer(verdict: "from_discussion")
    data["verdicts"][0]["source_message_id"] = nil
    ingest(data)
    expect(run.reload.verdicts.first).to have_attributes(verdict: "from_discussion", source_message_id: nil)
    expect(CommitTopic.llm.where(commit_id: commit.id, topic_id: topic.id).count).to eq(1)
  end

  it "writes origin from the index, trailer when absent, extra for extras" do
    found = landed
    index["candidates"][0]["origin"] = "overlap"
    ingest(answer.merge("extra_commits" => [ extra(found.sha) ]))
    expect(run.verdicts.find_by(commit_id: commit.id).origin).to eq("overlap")
    expect(run.verdicts.find_by(commit_id: found.id).origin).to eq("extra")

    index["candidates"][0].delete("origin")
    ingest(answer)
    expect(run.verdicts.find_by(commit_id: commit.id).origin).to eq("trailer")
  end

  it "requires change_level for modified and partial only" do
    cases = {
      "modified without level" => [ "modified", nil ],
      "partial with bogus level" => [ "partial", "huge" ],
      "as_is with level" => [ "as_is", "light" ],
      "from_discussion with level" => [ "from_discussion", "moderate" ]
    }
    cases.each do |name, (verdict, level)|
      run.update!(status: "running", error: nil)
      data = answer(verdict: verdict)
      data["verdicts"][0]["change_level"] = level
      expect { ingest(data) }.to raise_error(described_class::Error, /change_level/), name
      expect(run.reload.status).to eq("failed"), name
    end
    found = landed
    expect { ingest(answer.merge("extra_commits" => [ extra(found.sha, change_level: nil) ])) }.to raise_error(described_class::Error, /change_level/)
  end

  def review(name, coverage: "final", ids: nil, note: "looked at it")
    { "reviewer" => name, "reviewed_message_ids" => ids || [ m2.id ], "coverage" => coverage, "note" => note }
  end

  def suggestion(name, message: nil, coverage: "final", ids: nil, confidence: 0.9, note: "found a bug")
    { "reviewer" => name, "reviewer_message_id" => message, "reviewed_message_ids" => ids || [ m2.id ],
      "coverage" => coverage, "confidence" => confidence, "note" => note }
  end

  it "matches reviewers to trailers, drops strangers, pads the rest as not assessed" do
    index["candidates"][0]["reviewers"] = [ "Alice Smith", "Bob Jones", "Dan Hill" ]
    data = answer
    data["verdicts"][0]["reviews"] = [ review("alice smith"), review("Carol King"), review("DAN HILL", coverage: "earlier", ids: [ m1.id ]),
                                       review("Alice Smith", coverage: "none") ]
    ingest(data)
    row = run.reload.verdicts.first
    expect(row.reviews).to eq([
      { "reviewer" => "Alice Smith", "reviewed_message_ids" => [ m2.id ], "coverage" => "final", "note" => "looked at it", "source" => "trailer" },
      { "reviewer" => "Bob Jones", "reviewed_message_ids" => [], "coverage" => "none", "note" => "not assessed", "source" => "trailer" },
      { "reviewer" => "Dan Hill", "reviewed_message_ids" => [ m1.id ], "coverage" => "earlier", "note" => "looked at it", "source" => "trailer" }
    ])
    expect(row).to have_attributes(reviewers_final: 1, reviewers_earlier: 1, reviewers_none: 1)
    expect(run.error).to eq("reviewer not in trailers: Carol King for #{commit.sha}")
  end

  it "counts a committer credited as reviewer as final whatever the model said" do
    index["candidates"][0].merge!("reviewers" => [ "Alice Smith", "Bob Jones" ], "committer_reviewers" => [ "Alice Smith" ])
    data = answer
    data["verdicts"][0]["reviews"] = [ review("Alice Smith", coverage: "none", ids: [], note: "silent in the thread"),
                                       review("Bob Jones", coverage: "earlier", ids: [ m1.id ]) ]
    ingest(data)
    row = run.reload.verdicts.first
    expect(row.reviews).to eq([
      { "reviewer" => "Alice Smith", "reviewed_message_ids" => [ m2.id ], "coverage" => "final", "note" => "committed the patch; silent in the thread", "source" => "trailer" },
      { "reviewer" => "Bob Jones", "reviewed_message_ids" => [ m1.id ], "coverage" => "earlier", "note" => "looked at it", "source" => "trailer" }
    ])
    expect(row).to have_attributes(reviewers_final: 1, reviewers_earlier: 1, reviewers_none: 0)
  end

  it "drops reviews on extras with a note" do
    found = landed
    ex = extra(found.sha).merge("reviews" => [ review("Someone Else") ])
    ingest(answer.merge("extra_commits" => [ ex ]))
    row = run.verdicts.find_by(commit_id: found.id)
    expect(row.reviews).to eq([])
    expect(row.reviewers_final).to eq(0)
    expect(run.reload.error).to eq("reviews ignored for extra #{found.sha}: no trailer reviewers, use suggested_reviews")
  end

  it "rejects malformed reviews" do
    index["candidates"][0]["reviewers"] = [ "Alice Smith" ]
    bad = {
      "not an array" => "nope",
      "non-hash entry" => [ 1 ],
      "blank reviewer" => [ review("") ],
      "bad coverage" => [ review("Alice Smith", coverage: "partial") ],
      "unknown message" => [ review("Alice Smith", ids: [ 0 ]) ],
      "ids not an array" => [ review("Alice Smith", ids: m2.id) ]
    }
    bad.each do |name, reviews|
      run.update!(status: "running", error: nil)
      data = answer
      data["verdicts"][0]["reviews"] = reviews
      expect { ingest(data) }.to raise_error(described_class::Error), name
      expect(run.reload.status).to eq("failed"), name
      expect(run.verdicts.count).to eq(0), name
    end
  end

  it "normalizes message and commit references in stored text" do
    index["candidates"][0]["reviewers"] = [ "Alice Smith" ]
    other = landed
    data = answer
    data["lineage"][1]["reason"] = "rebased per messages/1.txt"
    data["verdicts"][0]["evidence"] = "see message #{m1.id} and #{other.sha}, also #{commit.sha}"
    data["verdicts"][0]["reviews"] = [ review("Alice Smith", note: "in message #{m2.id}") ]
    data["story"] = [ " ends in #{commit.sha} ", "", "after [msg:#{m1.id}]" ]
    ingest(data)
    run.reload
    expect(run.lineages.find_by(message_id: m2.id).reason).to eq("rebased per [msg:#{m1.id}]")
    expect(run.verdicts.first.evidence).to eq("see [msg:#{m1.id}] and [commit:#{other.sha}], also [commit:#{commit.sha}]")
    expect(run.verdicts.first.reviews.first["note"]).to eq("in [msg:#{m2.id}]")
    expect(run.story).to eq("ends in [commit:#{commit.sha}]\nafter [msg:#{m1.id}]")
    expect(run.raw_result["story"]).to eq(data["story"])
  end

  it "still takes a string story from an older bundle" do
    data = answer
    data["story"] = "v1 then commit"
    ingest(data)
    expect(run.reload.story).to eq("v1 then commit")
  end

  it "rejects a story that is neither a string nor strings" do
    data = answer
    data["story"] = [ "ok", 3 ]
    expect { ingest(data) }.to raise_error(described_class::Error, /story/)
  end

  it "rejects verdicts in lineage mode" do
    expect { ingest(answer, mode: "lineage") }.to raise_error(described_class::Error, /lineage mode/)
    expect(run.reload.status).to eq("failed")

    run.update!(status: "running", error: nil)
    ingest(answer.merge("verdicts" => [], "extra_commits" => []), mode: "lineage")
    expect(run.reload.status).to eq("done")
  end

  it "takes extra commits in lineage mode" do
    found = landed
    ingest(answer.merge("verdicts" => [], "extra_commits" => [ extra(found.sha) ]), mode: "lineage")
    expect(run.reload.status).to eq("done")
    expect(run.verdicts.sole).to have_attributes(commit_id: found.id, extra: true)
    expect(CommitTopic.llm.where(topic_id: topic.id).pluck(:commit_id)).to eq([ found.id ])
  end

  it "keeps llm links and authors on a lineage-only ingest" do
    create(:commit_topic, commit: commit, topic: topic, source: "llm", confidence: 0.9)
    create(:commit_person, commit: commit, role: "author", source: "llm", confidence: 0.9)
    ingest(answer.merge("verdicts" => [], "extra_commits" => []), mode: "lineage")
    expect(run.reload.status).to eq("done")
    expect(CommitTopic.llm.where(commit_id: commit.id, topic_id: topic.id).count).to eq(1)
    expect(CommitPerson.llm.where(commit_id: commit.id, role: "author").count).to eq(1)
  end

  it "rejects malformed extras" do
    found = landed
    bad = {
      "not an array" => "nope",
      "non-hash entry" => [ 1 ],
      "bad verdict" => [ extra(found.sha, verdict: "not_this_thread") ],
      "bad sha" => [ extra(nil) ],
      "unknown source" => [ extra(found.sha, source: 0) ],
      "bad confidence" => [ extra(found.sha, confidence: 2) ]
    }
    bad.each do |name, extras|
      run.update!(status: "running", error: nil)
      expect { ingest(answer.merge("extra_commits" => extras)) }.to raise_error(described_class::Error), name
      expect(run.reload.status).to eq("failed"), name
      expect(run.verdicts.count).to eq(0), name
    end
  end

  describe "suggested reviewers" do
    it "stores them as llm rows, dedupes by name, normalizes notes and counts them" do
      data = answer
      data["verdicts"][0]["suggested_reviews"] = [
        suggestion(" Carol King "), suggestion("carol  king", coverage: "earlier"),
        suggestion("Dan Hill", coverage: "earlier", ids: [ m1.id ], confidence: 0.6, note: "tested message #{m1.id}") ]
      ingest(data)
      row = run.reload.verdicts.first
      expect(row.reviews).to eq([
        { "reviewer" => "Carol King", "reviewed_message_ids" => [ m2.id ], "coverage" => "final", "note" => "found a bug",
          "source" => "llm", "reviewer_message_id" => nil, "confidence" => 0.9 },
        { "reviewer" => "Dan Hill", "reviewed_message_ids" => [ m1.id ], "coverage" => "earlier", "note" => "tested [msg:#{m1.id}]",
          "source" => "llm", "reviewer_message_id" => nil, "confidence" => 0.6 } ])
      expect(row).to have_attributes(reviewers_final: 1, reviewers_earlier: 1, reviewers_none: 0)
      expect(run.error).to be_nil
    end

    it "ignores them outside full runs" do
      data = answer
      data["verdicts"][0]["suggested_reviews"] = [ suggestion("Carol King") ]
      ingest(data, mode: "trailer")
      expect(run.reload.verdicts.first.reviews).to eq([])
      expect(run.error).to eq("suggested reviewers ignored for #{commit.sha}: trailer run")
    end

    it "ignores them on a commit with trailer reviewers or a rejected verdict, with a note" do
      index["candidates"][0]["reviewers"] = [ "Alice Smith" ]
      data = answer
      data["verdicts"][0]["reviews"] = [ review("Alice Smith") ]
      data["verdicts"][0]["suggested_reviews"] = [ suggestion("Carol King") ]
      ingest(data)
      expect(run.reload.verdicts.first.reviews.map { |r| r["reviewer"] }).to eq([ "Alice Smith" ])
      expect(run.error).to eq("suggested reviewers ignored for #{commit.sha}: has trailer reviewers")

      index["candidates"][0].delete("reviewers")
      data = answer(verdict: "not_this_thread")
      data["verdicts"][0]["suggested_reviews"] = [ suggestion("Carol King") ]
      ingest(data)
      expect(run.reload.verdicts.first.reviews).to eq([])
      expect(run.error).to eq("suggested reviewers ignored for #{commit.sha}: verdict not_this_thread")
    end

    it "takes suggestions on an extra that also sent reviews" do
      found = landed
      ex = extra(found.sha).merge("reviews" => [ review("Someone Else") ], "suggested_reviews" => [ suggestion("Someone Else") ])
      ingest(answer.merge("extra_commits" => [ ex ]))
      row = run.verdicts.find_by(commit_id: found.id)
      expect(row.reviews.sole).to include("reviewer" => "Someone Else", "source" => "llm")
      expect(run.reload.error).to eq("reviews ignored for extra #{found.sha}: no trailer reviewers, use suggested_reviews")
    end

    it "fails on a malformed list even where it would be dropped" do
      data = answer(verdict: "not_this_thread")
      data["verdicts"][0]["suggested_reviews"] = [ suggestion("Carol King", coverage: "none") ]
      expect { ingest(data) }.to raise_error(described_class::Error, /coverage/)
      expect(run.reload.status).to eq("failed")
    end

    it "rejects malformed entries" do
      stranger = create(:message)
      bad = {
        "not an array" => "nope",
        "non-hash entry" => [ 1 ],
        "blank reviewer" => [ suggestion(" ") ],
        "coverage none" => [ suggestion("Carol King", coverage: "none") ],
        "unknown reviewer message" => [ suggestion("Carol King", message: stranger.id) ],
        "unknown reviewed message" => [ suggestion("Carol King", ids: [ 0 ]) ],
        "ids not an array" => [ suggestion("Carol King", ids: m2.id) ],
        "bad confidence" => [ suggestion("Carol King", confidence: 1.5) ]
      }
      bad.each do |name, list|
        run.update!(status: "running", error: nil)
        data = answer
        data["verdicts"][0]["suggested_reviews"] = list
        expect { ingest(data) }.to raise_error(described_class::Error), name
        expect(run.reload.status).to eq("failed"), name
        expect(run.verdicts.count).to eq(0), name
      end
      run.update!(status: "running", error: nil)
      found = landed
      ex = extra(found.sha).merge("suggested_reviews" => [ suggestion("Carol King", coverage: "none") ])
      expect { ingest(answer.merge("extra_commits" => [ ex ])) }.to raise_error(described_class::Error, /coverage/)
    end

    describe "commit_people rows" do
      def llm_reviewers(c = commit) = CommitPerson.llm.where(commit_id: c.id, role: "reviewer")

      def suggested(*entries, verdict: "as_is", confidence: 0.9)
        answer(verdict: verdict, confidence: confidence).tap { |d| d["verdicts"][0]["suggested_reviews"] = entries }
      end

      it "credits the sender of reviewer_message_id with the entry confidence" do
        reply = create(:message, topic: topic, sender: create(:alias), created_at: 12.hours.ago)
        ingest(suggested(suggestion("Whoever", message: reply.id, confidence: 0.85)))
        expect(llm_reviewers.sole).to have_attributes(person_id: reply.sender_person_id, raw_name: reply.sender.name,
                                                      raw_email: reply.sender.email, confidence: 0.85)
      end

      it "resolves a bare name among the senders, else keeps the raw name" do
        carol = create(:alias, name: "Carol King", email: "carol@example.org")
        create(:message, topic: topic, sender_alias: carol, created_at: 12.hours.ago)
        ingest(suggested(suggestion(" carol king "), suggestion("Dan Drifter")))
        rows = llm_reviewers.order(:id).to_a
        expect(rows.first).to have_attributes(person_id: carol.person_id, raw_name: "Carol King", raw_email: "carol@example.org")
        expect(rows.last).to have_attributes(person_id: nil, raw_name: "Dan Drifter", raw_email: nil)
      end

      it "writes nothing below either threshold, on a rejected verdict, or without linking" do
        ingest(suggested(suggestion("Carol King", confidence: 0.7)))
        expect(llm_reviewers).to be_empty
        ingest(suggested(suggestion("Carol King"), confidence: 0.7))
        expect(llm_reviewers).to be_empty
        ingest(suggested(suggestion("Carol King"), verdict: "not_this_thread"))
        expect(llm_reviewers).to be_empty
        ingest(suggested(suggestion("Carol King")), link: false)
        expect(llm_reviewers).to be_empty
      end

      it "skips anyone with a parsed credit on the commit" do
        reply = create(:message, topic: topic, created_at: 12.hours.ago)
        create(:commit_person, commit: commit, role: "author", source: "parsed", person: Person.find(reply.sender_person_id), raw_name: "S. Body")
        create(:commit_person, commit: commit, role: "committer", source: "parsed", person: nil, raw_name: "Dan Hill")
        create(:commit_person, commit: commit, role: "tested_by", source: "parsed", person: nil, raw_name: "Tess Tester")
        ingest(suggested(suggestion("Somebody", message: reply.id), suggestion("dan hill"), suggestion("tess tester"), suggestion("Carol King")))
        expect(llm_reviewers.pluck(:raw_name)).to eq([ "Carol King" ])
      end

      it "does not credit the llm author as reviewer too" do
        data = suggested(suggestion("Patch Sender", message: m2.id), verdict: "modified")
        data["verdicts"][0]["change_level"] = "light"
        ingest(data)
        expect(CommitPerson.llm.where(commit_id: commit.id).pluck(:role)).to eq([ "author" ])
      end

      it "keeps the higher confidence when two names resolve to the same person" do
        reply = create(:message, topic: topic, sender: create(:alias), created_at: 12.hours.ago)
        ingest(suggested(suggestion("Carol King", message: reply.id, confidence: 0.85),
                         suggestion("C. King", message: reply.id, confidence: 0.95)))
        expect(llm_reviewers.sole).to have_attributes(person_id: reply.sender_person_id, confidence: 0.95)
      end

      it "replaces its rows on re-ingest and drops rows of commits an earlier run linked" do
        other = landed
        create(:commit_topic, commit: other, topic: topic, source: "llm", confidence: 0.9)
        create(:commit_person, commit: other, role: "reviewer", source: "llm", confidence: 0.9)
        ingest(suggested(suggestion("Carol King", confidence: 0.85)))
        ingest(suggested(suggestion("Carol King", confidence: 0.95)))
        expect(llm_reviewers.pluck(:confidence)).to eq([ 0.95 ])
        expect(llm_reviewers(other)).to be_empty
      end

      it "credits reviewers of extra commits" do
        found = landed
        ex = extra(found.sha).merge("suggested_reviews" => [ suggestion("Someone Else") ])
        ingest(answer.merge("extra_commits" => [ ex ]))
        expect(llm_reviewers(found).sole).to have_attributes(raw_name: "Someone Else", confidence: 0.9)
      end
    end
  end

  describe "committer as reviewer" do
    let(:committer_person) { create(:person) }

    before do
      create(:commit_person, commit: commit, role: "committer", person: committer_person, raw_name: "Neil Conway", raw_email: "neil@example.com")
    end

    def implied = CommitPerson.committer_sourced.where(commit_id: commit.id)

    def modified(**fields)
      answer(verdict: "modified", confidence: 0.9).tap { |d| d["verdicts"][0].merge!("change_level" => "light", **fields) }
    end

    it "credits the committer when the model attributes the patch to someone else" do
      ingest(modified)
      expect(implied.sole).to have_attributes(role: "reviewer", person_id: committer_person.id)
      row = run.reload.verdicts.first
      expect(row.reviews).to eq([ { "reviewer" => "Neil Conway", "reviewed_message_ids" => [ m2.id ], "coverage" => "final",
                                    "note" => "committed the patch", "source" => "committer" } ])
      expect(row.reviewers_final).to eq(1)
    end

    it "writes nothing when the committer is the llm author, and removes a stale row on rerun" do
      ingest(modified)
      expect(implied.count).to eq(1)
      neil = create(:alias, person: committer_person, name: "Neil Conway", email: "neil@example.com")
      reply = create(:message, topic: topic, sender_alias: neil, created_at: 12.hours.ago)
      ingest(modified("author_message_id" => reply.id))
      expect(implied).to be_empty
      expect(run.reload.verdicts.first.reviews).to eq([])
    end

    it "does not double a committer already in the trailer reviewers" do
      index["candidates"][0].merge!("reviewers" => [ "Neil Conway" ], "committer_reviewers" => [ "Neil Conway" ])
      create(:commit_person, commit: commit, role: "reviewer", person: committer_person, raw_name: "Neil Conway", raw_email: "neil@example.com")
      data = modified
      data["verdicts"][0]["reviews"] = [ review("Neil Conway", coverage: "none", ids: [], note: "silent") ]
      ingest(data)
      expect(implied).to be_empty
      row = run.reload.verdicts.first
      expect(row.reviews.map { |r| r["reviewer"] }).to eq([ "Neil Conway" ])
      expect(row.reviews.first["coverage"]).to eq("final")
    end

    it "removes the committer row of a commit a rerun no longer judges" do
      ingest(modified)
      expect(implied.count).to eq(1)
      expect(CommitTopic.llm.where(commit_id: commit.id, topic_id: topic.id)).to exist
      other = landed
      index["candidates"] << { "sha" => other.sha }
      ingest(answer(sha: other.sha))
      expect(CommitPerson.llm.where(commit_id: commit.id)).to be_empty
      expect(implied).to be_empty
    end

    it "skips the mirror when a suggested reviewer already carries the committer's name" do
      ingest(modified("suggested_reviews" => [ suggestion("Neil Conway") ]))
      row = run.reload.verdicts.first
      expect(row.reviews.map { |r| [ r["reviewer"], r["source"] ] }).to eq([ [ "Neil Conway", "llm" ] ])
      expect(row.reviewers_final).to eq(1)
    end

    it "does not mirror onto a rejected verdict" do
      create(:commit_person, commit: commit, role: "author", person: create(:person), raw_name: "Someone Else", raw_email: "else@example.com")
      ingest(answer(verdict: "not_this_thread"))
      expect(implied.sole).to have_attributes(role: "reviewer", person_id: committer_person.id)
      expect(run.reload.verdicts.first.reviews).to eq([])
    end

    it "writes nothing without linking" do
      ingest(modified, link: false)
      expect(implied).to be_empty
      expect(run.reload.verdicts.first.reviews).to eq([])
    end
  end

  describe "other_thread" do
    it "clears source and author, links nothing, credits nothing" do
      data = answer(verdict: "other_thread", confidence: 0.95)
      data["verdicts"][0].merge!("author_name" => "X", "author_message_id" => m1.id, "change_level" => "light",
                                 "co_authors" => [ { "name" => "Y", "message_id" => nil } ])
      ingest(data)
      v = run.reload.verdicts.sole
      expect(run.status).to eq("done")
      expect([ v.verdict, v.source_message_id, v.author_name, v.change_level, v.co_authors ]).to eq([ "other_thread", nil, nil, nil, [] ])
      expect(run.error).to include("other_thread")
      expect(CommitTopic.llm.where(commit: commit)).to be_empty
      expect(CommitPerson.llm.where(commit: commit)).to be_empty
    end
  end

  describe "limits" do
    def name_entry(name) = { "name" => name, "message_id" => nil }

    def suggestions(count, **fields)
      Array.new(count) { |i| suggestion("Reviewer #{i}").merge(fields.transform_keys(&:to_s)) }
    end

    def with_verdict(**fields) = answer.tap { |d| d["verdicts"][0].merge!(fields.transform_keys(&:to_s)) }

    def with_extra(**fields) = answer.merge("extra_commits" => [ extra("e" * 40).merge(fields.transform_keys(&:to_s)) ])

    def refused(data, message, **opts)
      run.update!(status: "running", error: nil, story: nil)
      expect { ingest(data, **opts) }.to raise_error(described_class::Error, message)
      expect(run.reload).to have_attributes(status: "failed", raw_result: nil, story: nil)
      expect([ run.lineages.count, run.verdicts.count, CommitTopic.llm.count, CommitPerson.llm.count ]).to eq([ 0, 0, 0, 0 ])
    end

    it "takes a result with everything at its limit" do
      found = Array.new(50) { landed.sha }
      data = with_verdict(evidence: "e" * 2000, author_name: "a" * 100, suggested_reviews: suggestions(30, note: "n" * 2000),
                          co_authors: Array.new(20) { |i| name_entry("c#{i}".ljust(100, "x")) })
      data["lineage"][0]["reason"] = "r" * 2000
      data["extra_commits"] = found.map { |sha| extra(sha) }
      data["story"] = [ "s" * 15_000, "t" * 14_999 ]
      ingest(data)
      expect(run.reload).to have_attributes(status: "done", error: nil)
      expect(run.verdicts.count).to eq(51)
    end

    it "does not parse a file over the limit" do
      allow(JSON).to receive(:parse).and_call_original
      refused(answer.merge("x" => "y" * 500_000), /larger than 500000 bytes/)
      expect(JSON).not_to have_received(:parse)
    end

    it "fails as a whole over a count, also for entries that would be dropped" do
      refused(answer.merge("extra_commits" => Array.new(51) { extra(commit.sha) }), /more than 50 extra_commits/)
      refused(with_verdict(co_authors: Array.new(21) { name_entry("Same") }), /more than 20 co_authors/)
      refused(with_extra(co_authors: Array.new(21) { name_entry("Same") }), /more than 20 co_authors/)
      refused(with_verdict(suggested_reviews: suggestions(31)), /more than 30 suggested_reviews/, mode: "trailer")
    end

    it "fails on text that is too long or no text" do
      { evidence: "evidence", author_name: "author_name" }.each do |key, what|
        max = key == :evidence ? 2000 : 100
        refused(with_verdict(key => "x" * (max + 1)), /#{what} for verdict .* is longer than #{max} characters/)
        refused(with_extra(key => "x" * (max + 1)), /#{what} for extra commit .* is longer than #{max} characters/)
        refused(with_verdict(key => [ "x" ]), /#{what} for verdict .* is not text/)
      end
      refused(with_verdict(evidence: nil), /evidence .* is not text/)
      refused(with_verdict(co_authors: [ name_entry("x" * 101) ]), /co_author .* longer than 100/)
      refused(with_verdict(reviews: [ review("R", note: "x" * 2001) ]), /review note .* longer than 2000/)
      refused(with_verdict(suggested_reviews: [ suggestion("x" * 101) ]), /suggested reviewer .* longer than 100/)
      refused(with_verdict(suggested_reviews: suggestions(1, note: 7)), /review note .* is not text/)
      refused(answer.tap { |d| d["lineage"][0]["reason"] = "x" * 2001 }, /reason of lineage is longer than 2000/)
      refused(answer.tap { |d| d["lineage"][0]["reason"] = nil }, /reason of lineage is not text/)
      refused(answer.merge("story" => [ "s" * 15_000, "t" * 15_000 ]), /story is longer than 30000/)
      refused(answer.merge("story" => "s" * 30_001), /story is longer than 30000/)
    end

    it "keeps names on one line without control or format characters, longer text may have them" do
      [ "Al\nice", "Al\u202eice", "Al\u200bice", "Alice\n" ].each do |name|
        refused(with_verdict(author_name: name), /author_name .* control or format/)
        refused(with_verdict(co_authors: [ name_entry(name) ]), /co_author .* control or format/)
        refused(with_extra(suggested_reviews: [ suggestion(name) ]), /suggested reviewer .* control or format/)
      end
      run.update!(status: "running", error: nil)
      ingest(with_verdict(evidence: "a\nb"))
      expect(run.reload.status).to eq("done")
    end

    it "takes only whole shas" do
      [ "e" * 39, "e" * 41, "#{"e" * 40}\n", "HEAD", nil, 7 ].each do |sha|
        refused(answer.merge("extra_commits" => [ extra(sha) ]), /bad sha for extra commit/)
      end
    end

    it "takes extra commits only in the modes that ask for them" do
      found = landed
      %w[trailer update discussion].each do |mode|
        index["base_run_id"] = create(:patchset_run, topic:, status: "done").id
        refused(answer.merge("extra_commits" => [ extra(found.sha) ]), "#{mode} mode allows no extra_commits", mode:)
      end
      run.update!(status: "running", error: nil)
      ingest(answer.merge("extra_commits" => [ extra(found.sha) ]), mode: "full")
      expect(run.verdicts.where(commit_id: found.id).count).to eq(1)
    end
  end

  describe "dates" do
    let(:start) { Time.utc(2026, 5, 1, 12) }
    let(:commit) { create(:commit, committed_at: start + 10.days) }
    let(:m1) { create(:message, topic:, is_patch_submission: true, created_at: start) }
    let(:m2) { create(:message, topic:, is_patch_submission: true, created_at: start + 1.day) }
    let(:limit) { commit.committed_at + 24.hours }

    def mail(at, name = nil, **attrs)
      attrs[:sender_alias] = create(:alias, name:) if name
      create(:message, topic:, created_at: at, **attrs)
    end

    def credits(c = commit) = CommitPerson.llm.where(commit_id: c.id).order(:id).pluck(:role, :person_id, :raw_name)

    def named(**fields) = answer.tap { |d| d["verdicts"][0].merge!(fields.transform_keys(&:to_s)) }

    it "drops an extra commit from more than a day before the thread and uses the rest" do
      old = create(:commit, committed_at: start - 24.hours - 1.second)
      edge = create(:commit, committed_at: start - 24.hours)
      ingest(answer.merge("extra_commits" => [ extra(old.sha), extra(edge.sha) ]))
      expect(run.reload).to have_attributes(status: "done", error: "extra commit #{old.sha} dropped: older than the thread")
      expect(run.verdicts.pluck(:commit_id)).to match_array([ commit.id, edge.id ])
      expect(CommitTopic.llm.pluck(:commit_id)).to match_array([ commit.id, edge.id ])
      expect(credits(old)).to be_empty
    end

    it "credits nobody for a named mail that is too late, without a fallback" do
      on_time = mail(limit, "On Time")
      mail(start + 2.days, "Too Late")
      late = mail(limit + 1.second, "Too Late")

      ingest(named(author_name: "On Time", author_message_id: late.id, co_authors: [ { "name" => "Too Late", "message_id" => late.id } ],
                   suggested_reviews: [ suggestion("Too Late", message: late.id) ]))
      expect(credits).to be_empty

      ingest(named(author_message_id: on_time.id, co_authors: [ { "name" => "x", "message_id" => m1.id } ],
                   suggested_reviews: [ suggestion("x", message: late.id) ]))
      expect(credits).to eq([ [ "author", on_time.sender_person_id, "On Time" ], [ "co_author", m1.sender_person_id, m1.sender.name ] ])
    end

    it "does not credit the sender of a source patch that is too late" do
      m2.update!(created_at: limit)
      ingest(answer)
      expect(credits).to eq([ [ "author", m2.sender_person_id, m2.sender.name ] ])
      m2.update!(created_at: limit + 1.second)
      ingest(answer)
      expect(credits).to be_empty
    end

    it "matches a bare name only with senders who wrote in time, else it stays a name" do
      early = mail(limit, "Early Bird")
      late = mail(limit + 1.second, "Late Comer")
      ingest(named(author_name: "early bird", co_authors: [ { "name" => "Late Comer", "message_id" => nil } ]))
      expect(credits).to eq([ [ "author", early.sender_person_id, "Early Bird" ], [ "co_author", nil, "Late Comer" ] ])

      mail(start, sender_alias: late.sender)
      ingest(named(author_name: "Late Comer"))
      expect(credits).to eq([ [ "author", late.sender_person_id, "Late Comer" ] ])
    end

    it "asks each commit separately for the same sender" do
      sender = mail(limit + 1.hour, "Late Comer")
      newer = create(:commit, committed_at: limit + 1.day)
      ingest(named(author_name: "Late Comer").merge("extra_commits" => [ extra(newer.sha).merge("author_name" => "Late Comer") ]))
      expect(credits).to eq([ [ "author", nil, "Late Comer" ] ])
      expect(credits(newer)).to eq([ [ "author", sender.sender_person_id, "Late Comer" ] ])
    end

    it "holds for older verdicts of other threads too" do
      other = create(:topic)
      late = create(:message, topic: other, created_at: limit + 1.second)
      older = create(:commit_verdict, patchset_run: create(:patchset_run, topic: other), commit:, verdict: "as_is", source_message: late,
                                      change_level: nil, author_name: late.sender.name, author_message_id: late.id)
      ingest(answer)
      expect(credits).to eq([ [ "author", m2.sender_person_id, m2.sender.name ] ])

      late.update!(created_at: limit)
      ingest(answer)
      expect(credits.map(&:second)).to match_array([ m2.sender_person_id, late.sender_person_id ])
      expect(older.reload.author_message_id).to eq(late.id)
    end
  end

  describe "credits across threads" do
    let(:other) { create(:topic) }
    let(:other_patch) do
      create(:message, topic: other, is_patch_submission: true, sender: m2.sender, sender_person_id: m2.sender_person_id, created_at: 1.hour.ago)
    end

    def other_verdict(verdict: "partial", run: create(:patchset_run, topic: other), **attrs)
      create(:commit_verdict, patchset_run: run, commit: commit, verdict: verdict, source_message: verdict == "other_thread" ? nil : other_patch,
                              change_level: CommitVerdict::COMMITTED.include?(verdict) && verdict != "as_is" ? "light" : nil, **attrs)
    end

    def partial = answer(verdict: "partial").tap { |d| d["verdicts"][0]["change_level"] = "light" }
    def authors = CommitPerson.llm.where(commit: commit, role: "author")

    def ingest_other
      other_run = create(:patchset_run, topic: other, status: "running", started_at: 1.minute.ago, finished_at: nil)
      data = { "lineage" => [ { "message_id" => other_patch.id, "parent_message_id" => nil, "step_kind" => "new_series", "confidence" => 0.9, "reason" => "r" } ],
               "verdicts" => [ { "sha" => commit.sha, "verdict" => "partial", "change_level" => "light", "source_message_id" => other_patch.id,
                                 "confidence" => 0.9, "evidence" => "e" } ],
               "story" => [ "s" ] }
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "r.json"), JSON.dump(data))
        described_class.new(run: other_run, index: { "patchsets" => [ { "message_id" => other_patch.id } ], "candidates" => [ { "sha" => commit.sha } ] })
                       .call(File.join(dir, "r.json"))
      end
    end

    it "writes one author row when two threads credit the same sender" do
      ingest_other
      ingest(partial)
      expect(authors.pluck(:person_id, :topic_id)).to eq([ [ m2.sender_person_id, other.id ] ])
    end

    it "keeps the other thread's credit when this one flips to other_thread" do
      ingest(partial)
      ingest_other
      ingest(answer(verdict: "other_thread"))
      expect(authors.pluck(:person_id, :topic_id)).to eq([ [ m2.sender_person_id, other.id ] ])
    end

    it "reads only the other thread's current run" do
      other_verdict(run: create(:patchset_run, topic: other, created_at: 2.days.ago))
      other_verdict(verdict: "other_thread", run: create(:patchset_run, topic: other, created_at: 1.day.ago))
      ingest(answer(verdict: "other_thread"))
      expect(authors).to be_empty
    end

    it "does not credit an author of one thread as reviewer via the other" do
      other_verdict(reviews: [ { "reviewer" => "Patch Sender", "reviewer_message_id" => m2.id, "source" => "llm",
                                 "coverage" => "final", "reviewed_message_ids" => [], "confidence" => 0.9 } ])
      ingest(partial)
      expect(CommitPerson.llm.where(commit: commit).pluck(:role)).to eq([ "author" ])
    end

    it "drops stale and unscoped rows of the commit" do
      CommitPerson.create!(commit: commit, role: "author", raw_name: "Other", source: "llm", topic: other)
      CommitPerson.create!(commit: commit, role: "author", raw_name: "Old", source: "llm")
      ingest(answer)
      expect(CommitPerson.llm.where(commit: commit).pluck(:person_id, :topic_id)).to eq([ [ m2.sender_person_id, topic.id ] ])
    end
  end

  describe "rechecks" do
    let(:other) { create(:topic) }
    let(:other_run) { create(:patchset_run, topic: other, bundle_index: { "candidates" => [ { "sha" => commit.sha, "other_threads" => [] } ] }) }

    before do
      create(:commit_topic, commit: commit, topic: other)
      create(:commit_verdict, patchset_run: other_run, commit: commit, verdict: "as_is")
    end

    it "opens a recheck when the partner did not see this verdict" do
      ingest(answer)
      expect(LineageRecheck.open.pluck(:topic_id, :commit_id, :requested_by_run_id)).to eq([ [ other.id, commit.id, run.id ] ])
    end

    it "does not duplicate an open recheck" do
      2.times { ingest(answer) }
      expect(LineageRecheck.count).to eq(1)
    end

    it "opens one when the partner saw a different verdict" do
      other_run.update!(bundle_index: { "candidates" => [ { "sha" => commit.sha, "other_threads" =>
        [ { "topic_id" => topic.id, "verdict" => "as_is", "source_message_id" => m1.id } ] } ] })
      ingest(answer)
      expect(LineageRecheck.open.count).to eq(1)
    end

    it "does not when the partner saw the same verdict" do
      other_run.update!(bundle_index: { "candidates" => [ { "sha" => commit.sha, "other_threads" =>
        [ { "topic_id" => topic.id, "verdict" => "as_is", "source_message_id" => m2.id } ] } ] })
      ingest(answer)
      expect(LineageRecheck.count).to eq(0)
    end

    it "matches the partner verdict on a backport through the candidate's backports" do
      backport = landed(cherry_picked_from_sha: commit.sha)
      create(:commit_topic, commit: backport, topic: other)
      CommitVerdict.where(patchset_run: other_run).update_all(commit_id: backport.id)
      other_run.update!(bundle_index: { "candidates" => [ { "sha" => commit.sha, "backports" => [ backport.sha ], "other_threads" =>
        [ { "topic_id" => topic.id, "verdict" => "as_is", "source_message_id" => m2.id } ] } ] })
      ingest(answer)
      expect(LineageRecheck.count).to eq(0)
      other_run.update!(bundle_index: { "candidates" => [ { "sha" => commit.sha, "backports" => [ backport.sha ], "other_threads" => [] } ] })
      ingest(answer)
      expect(LineageRecheck.open.pluck(:topic_id, :commit_id)).to eq([ [ other.id, backport.id ] ])
    end

    it "ignores partners without a trailer link or with a non-committed verdict" do
      CommitTopic.where(topic: other).delete_all
      ingest(answer)
      expect(LineageRecheck.count).to eq(0)
      create(:commit_topic, commit: commit, topic: other)
      CommitVerdict.where(patchset_run: other_run).update_all(verdict: "not_this_thread")
      ingest(answer)
      expect(LineageRecheck.count).to eq(0)
    end

    it "opens rechecks without linking" do
      ingest(answer, link: false)
      expect(LineageRecheck.open.count).to eq(1)
    end

    it "does not for other_thread" do
      ingest(answer(verdict: "other_thread"))
      expect(LineageRecheck.count).to eq(0)
    end

    it "does not from a run with recheck candidates" do
      index["candidates"][0]["recheck"] = true
      ingest(answer)
      expect(LineageRecheck.count).to eq(0)
    end
  end

  describe "update mode" do
    let(:old_commit) { landed }
    let(:old_extra) { landed }
    let(:base) do
      create(:patchset_run, topic: topic, status: "done", mode: "trailer", through_message: m1,
                            raw_result: { "lineage" => [ { "message_id" => m1.id } ], "verdicts" => [ { "sha" => old_commit.sha } ],
                                          "extra_commits" => [ { "sha" => old_extra.sha } ], "story" => [ "old" ] }).tap do |r|
        create(:patchset_lineage, patchset_run: r, message: m1)
        create(:commit_verdict, patchset_run: r, commit: old_commit)
        create(:commit_verdict, patchset_run: r, commit: old_extra, extra: true, origin: "extra")
      end
    end
    let(:index) do
      { "patchsets" => [ { "message_id" => m1.id, "new" => false }, { "message_id" => m2.id, "new" => true } ],
        "candidates" => [ { "sha" => commit.sha, "origin" => "trailer" } ], "base_run_id" => base.id }
    end
    let(:new_lineage) { [ { "message_id" => m2.id, "parent_message_id" => m1.id, "step_kind" => "rebase", "confidence" => 0.8, "reason" => "r" } ] }

    def update_answer(**opts) = answer(lineage: new_lineage, **opts).merge("extra_commits" => [])

    it "carries the base rows forward and merges raw_result" do
      ingest(update_answer, mode: "update")
      expect(run.reload.status).to eq("done")
      expect(run.lineages.pluck(:message_id)).to contain_exactly(m1.id, m2.id)
      expect(run.verdicts.pluck(:commit_id)).to contain_exactly(old_commit.id, old_extra.id, commit.id)
      expect(run.raw_result["lineage"].map { |l| l["message_id"] }).to eq([ m1.id, m2.id ])
      expect(run.raw_result["verdicts"].map { |v| v["sha"] }).to eq([ old_commit.sha, commit.sha ])
      expect(run.raw_result["extra_commits"].map { |v| v["sha"] }).to eq([ old_extra.sha ])
      expect(run.raw_result["story"]).to eq([ "v1 then v2", "then commit" ])
      expect(run.raw_result["update"]["lineage"]).to eq(new_lineage)
    end

    it "leaves old llm links and credits alone" do
      create(:commit_topic, topic: topic, commit: old_extra, source: "llm", confidence: 0.9)
      create(:commit_person, commit: old_extra, role: "author", raw_name: "Old", source: "llm", confidence: 0.9)
      ingest(update_answer, mode: "update")
      expect(CommitTopic.llm.where(topic_id: topic.id).pluck(:commit_id)).to include(old_extra.id)
      expect(CommitPerson.llm.where(commit_id: old_extra.id).count).to eq(1)
    end

    it "drops lineage for an old patchset with a note, still rejects unknown ids" do
      bad = new_lineage + [ { "message_id" => m1.id, "parent_message_id" => nil, "step_kind" => "new_series", "confidence" => 1, "reason" => "r" } ]
      ingest(answer(lineage: bad).merge("extra_commits" => []), mode: "update")
      expect(run.reload.status).to eq("done")
      expect(run.error).to include("lineage for old patchset #{m1.id} dropped")
      expect(run.lineages.pluck(:message_id)).to contain_exactly(m1.id, m2.id)
      expect(run.raw_result["lineage"].map { |l| l["message_id"] }).to eq([ m1.id, m2.id ])

      stranger = new_lineage + [ new_lineage[0].merge("message_id" => create(:message, topic: topic).id) ]
      expect { ingest(answer(lineage: stranger).merge("extra_commits" => []), mode: "update") }
        .to raise_error(described_class::Error, /unknown message id/)
    end

    it "still rejects missing lineage for a new patchset" do
      expect { ingest(answer(lineage: []).merge("extra_commits" => []), mode: "update") }
        .to raise_error(described_class::Error, /lineage missing for message #{m2.id}/)
    end

    it "drops a verdict on a commit the base run judged, still rejects unknown shas" do
      data = update_answer
      data["verdicts"] << data["verdicts"][0].merge("sha" => old_commit.sha)
      ingest(data, mode: "update")
      expect(run.reload.error).to include("verdict for #{old_commit.sha} dropped: judged by the base run")
      expect(run.verdicts.pluck(:commit_id)).to contain_exactly(old_commit.id, old_extra.id, commit.id)
      expect(run.raw_result["verdicts"].map { |v| v["sha"] }).to eq([ old_commit.sha, commit.sha ])

      data = update_answer
      data["verdicts"] << data["verdicts"][0].merge("sha" => landed.sha)
      expect { ingest(data, mode: "update") }.to raise_error(described_class::Error, /unknown sha/)
    end

    it "keeps base rows over new ones for the same patchset or commit" do
      create(:patchset_lineage, patchset_run: base, message: m2, parent_message_id: nil, step_kind: "new_series")
      create(:commit_verdict, patchset_run: base, commit: commit, verdict: "undecided")
      ingest(update_answer, mode: "update")
      expect(run.reload.status).to eq("done")
      expect(run.error).to include("lineage for #{m2.id} dropped: carried", "verdict for #{commit.sha} dropped: carried")
      expect(run.lineages.find_by(message_id: m2.id).step_kind).to eq("new_series")
      expect(run.verdicts.find_by(commit_id: commit.id).verdict).to eq("undecided")
    end

    it "builds an update on top of an update" do
      ingest(update_answer, mode: "update")
      m3 = create(:message, topic: topic, is_patch_submission: true, created_at: 1.hour.ago)
      commit2 = landed
      run2 = create(:patchset_run, topic: topic, status: "running", mode: "update", started_at: 1.minute.ago, finished_at: nil)
      index2 = { "patchsets" => [ { "message_id" => m1.id, "new" => false }, { "message_id" => m2.id, "new" => false },
                                  { "message_id" => m3.id, "new" => true } ],
                 "candidates" => [ { "sha" => commit2.sha, "origin" => "trailer" } ], "base_run_id" => run.id }
      data = { "lineage" => [ { "message_id" => m3.id, "parent_message_id" => m2.id, "step_kind" => "rebase", "confidence" => 0.8, "reason" => "r" } ],
               "verdicts" => [ { "sha" => commit2.sha, "verdict" => "as_is", "source_message_id" => m3.id, "confidence" => 0.9, "evidence" => "e" } ],
               "extra_commits" => [], "story" => [ "v3" ] }
      Dir.mktmpdir do |dir|
        path = File.join(dir, "result.json")
        File.write(path, JSON.dump(data))
        described_class.new(run: run2, index: index2, mode: "update").call(path)
      end

      run2.reload
      expect(run2.status).to eq("done")
      expect(run2.lineages.pluck(:message_id)).to contain_exactly(m1.id, m2.id, m3.id)
      expect(run2.verdicts.pluck(:commit_id)).to contain_exactly(old_commit.id, old_extra.id, commit.id, commit2.id)
      expect(run2.verdicts.find_by(commit_id: old_extra.id)).to have_attributes(extra: true, origin: "extra")
      expect(run2.raw_result["lineage"].map { |l| l["message_id"] }).to eq([ m1.id, m2.id, m3.id ])
      expect(run2.raw_result["verdicts"].map { |v| v["sha"] }).to eq([ old_commit.sha, commit.sha, commit2.sha ])
      expect(run2.raw_result["extra_commits"].map { |v| v["sha"] }).to eq([ old_extra.sha ])
      expect(run2.raw_result["update"]).to eq(data)
      expect(run.reload.verdicts.count).to eq(3)
    end

    it "replaces the base verdict for a recheck candidate and closes the recheck" do
      create(:commit_verdict, patchset_run: base, commit: commit, verdict: "as_is")
      base.update!(raw_result: base.raw_result.merge("verdicts" => [ { "sha" => old_commit.sha }, { "sha" => commit.sha, "verdict" => "as_is" } ]))
      index["candidates"][0]["recheck"] = true
      recheck = LineageRecheck.create!(topic: topic, commit: commit)
      ingest(update_answer(verdict: "other_thread"), mode: "update")
      expect(run.reload.status).to eq("done")
      expect(run.verdicts.where(commit: commit).pluck(:verdict)).to eq([ "other_thread" ])
      expect(run.raw_result["verdicts"].select { |v| v["sha"] == commit.sha }.map { |v| v["verdict"] }).to eq([ "other_thread" ])
      expect(recheck.reload.done_at).to be_present
    end

    it "rejects a missing candidate verdict" do
      data = update_answer.merge("verdicts" => [])
      expect { ingest(data, mode: "update") }.to raise_error(described_class::Error, /verdict missing for #{commit.sha}/)
    end

    it "rejects extra commits" do
      data = update_answer.merge("extra_commits" => [ { "sha" => landed.sha, "verdict" => "as_is", "confidence" => 1 } ])
      expect { ingest(data, mode: "update") }.to raise_error(described_class::Error, /no extra_commits/)
    end

    it "raises BaseGone without failing the run when the base run is gone" do
      index
      base.destroy!
      expect { ingest(update_answer, mode: "update") }.to raise_error(described_class::BaseGone)
      expect(run.reload.status).to eq("running")
    end
  end

  describe "discussion mode" do
    let(:report) { create(:message, topic: topic, created_at: 3.days.ago) }
    let(:fix) { create(:message, topic: topic, created_at: 2.days.ago) }

    def discussion_answer(**verdict)
      { "lineage" => [], "extra_commits" => [], "story" => [ "fixed inline" ],
        "verdicts" => [ { "sha" => commit.sha, "verdict" => "from_discussion", "source_message_id" => nil,
                          "author_name" => nil, "author_message_id" => nil, "confidence" => 0.9, "evidence" => "inline" }.merge(verdict) ] }
    end

    before { index.replace("patchsets" => [], "candidates" => [ { "sha" => commit.sha, "origin" => "trailer", "reviewers" => [ "Rev" ] } ]) }

    it "moves a message source to the author and clears it" do
      ingest(discussion_answer("source_message_id" => fix.id), mode: "discussion")
      v = run.reload.verdicts.sole
      expect(v).to have_attributes(source_message_id: nil, author_message_id: fix.id)
      expect(run.error).to include("source_message_id #{fix.id} is not a patchset")
      expect(CommitPerson.llm.where(commit_id: commit.id, role: "author").sole.person_id).to eq(fix.sender_person_id)
    end

    it "keeps a named author when clearing the source" do
      ingest(discussion_answer("source_message_id" => fix.id, "author_message_id" => report.id), mode: "discussion")
      expect(run.reload.verdicts.sole).to have_attributes(source_message_id: nil, author_message_id: report.id)
    end

    it "still rejects a source outside the topic, and a message source in other modes" do
      stranger = create(:message)
      expect { ingest(discussion_answer("source_message_id" => stranger.id), mode: "discussion") }
        .to raise_error(described_class::Error, /unknown source_message_id/)
      expect { ingest(discussion_answer("source_message_id" => fix.id), mode: "trailer") }
        .to raise_error(described_class::Error, /unknown source_message_id/)
    end

    it "drops reviewed ids that are not patchsets" do
      data = discussion_answer("reviews" => [ { "reviewer" => "Rev", "reviewed_message_ids" => [ fix.id ], "coverage" => "final", "note" => "n" } ])
      ingest(data, mode: "discussion")
      expect(run.reload.verdicts.sole.reviews.first).to include("reviewer" => "Rev", "reviewed_message_ids" => [], "coverage" => "final")
      expect(run.error).to include("reviewed message #{fix.id} is not a patchset")
      expect { ingest(data, mode: "trailer") }.to raise_error(described_class::Error, /unknown reviewed message/)
    end

    it "drops suggested reviewers without checking them" do
      index["candidates"][0]["reviewers"] = []
      data = discussion_answer("suggested_reviews" => [ { "reviewer" => "Sug", "reviewer_message_id" => -1, "reviewed_message_ids" => [ report.id ],
                                                          "coverage" => "final", "note" => "n", "confidence" => 0.9 } ])
      ingest(data, mode: "discussion")
      expect(run.reload.verdicts.sole.reviews).to eq([])
      expect(run.error).to include("suggested reviewers ignored for #{commit.sha}: discussion run")
    end

    it "is as lenient in an update run without patchsets" do
      base = create(:patchset_run, topic: topic, status: "done", mode: "discussion",
                                   raw_result: { "lineage" => [], "verdicts" => [], "extra_commits" => [], "story" => [ "old" ] })
      index["base_run_id"] = base.id
      data = discussion_answer("source_message_id" => fix.id,
                               "reviews" => [ { "reviewer" => "Rev", "reviewed_message_ids" => [ fix.id ], "coverage" => "final", "note" => "n" } ])
      ingest(data, mode: "update")
      v = run.reload.verdicts.sole
      expect(v).to have_attributes(source_message_id: nil, author_message_id: fix.id)
      expect(v.reviews.first["reviewed_message_ids"]).to eq([])
      index["patchsets"] = [ { "message_id" => m1.id, "new" => false } ]
      expect { ingest(data, mode: "update") }.to raise_error(described_class::Error, /unknown source_message_id/)
    end

    it "validates lineage normally when the bundle has patchsets" do
      index["patchsets"] = [ { "message_id" => m1.id } ]
      expect { ingest(discussion_answer, mode: "discussion") }.to raise_error(described_class::Error, /lineage missing for message #{m1.id}/)
      data = discussion_answer.merge("lineage" => [ { "message_id" => m1.id, "parent_message_id" => nil, "step_kind" => "new_series",
                                                      "confidence" => 0.7, "reason" => "nocfbot" } ])
      ingest(data, mode: "discussion")
      expect(run.reload.lineages.pluck(:message_id)).to eq([ m1.id ])
    end
  end
end
