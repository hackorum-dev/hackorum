require "rails_helper"

RSpec.describe CommitImport::Importer do
  around do |example|
    Dir.mktmpdir("commit-import") do |dir|
      @tmp = dir
      example.run
    end
  end

  def fixture_repo
    @fixture_repo ||= GitFixtureRepo.new(File.join(@tmp, "source"))
  end

  def importer(**kwargs)
    described_class.new(
      repository: CommitImport::Repository.new(path: fixture_repo.path),
      fetch: false,
      **kwargs
    )
  end

  describe "first import" do
    it "imports commits with metadata, branches and files" do
      sha = fixture_repo.commit(
        subject: "Fix the executor",
        files: { "src/backend/executor/execMain.c" => "a", "src/include/nodes/execnodes.h" => "b" },
        date: "2026-03-04T05:06:07+00:00",
        author_name: "Masahiko Sawada", author_email: "sawada.mshk@gmail.com"
      )

      importer.run!

      commit = Commit.find_by(sha: sha)
      expect(commit.subject).to eq("Fix the executor")
      expect(commit.branches).to eq([ "master" ])
      expect(commit.committed_at).to eq(Time.zone.parse("2026-03-04T05:06:07+00:00"))
      expect(commit.author_email).to eq("sawada.mshk@gmail.com")
      expect(commit.commit_files.pluck(:path)).to contain_exactly(
        "src/backend/executor/execMain.c", "src/include/nodes/execnodes.h"
      )
      expect(commit.lines_added).to eq(2)
      expect(commit.lines_removed).to eq(0)
    end

    it "records branch membership from every branch containing the commit" do
      sha = fixture_repo.commit(subject: "Shared change")
      fixture_repo.create_branch("REL_18_STABLE")

      importer.run!

      expect(Commit.find_by(sha: sha).branches).to contain_exactly("master", "REL_18_STABLE")
    end

    it "stores trailer people and the git committer" do
      body = "Reviewed-by: Tom Lane <tgl@sss.pgh.pa.us>\nAuthor: Dan Dev <dan@example.com>\n"
      sha = fixture_repo.commit(subject: "Credited change", body: body)

      importer.run!

      people = Commit.find_by(sha: sha).commit_people
      expect(people.parsed.where(role: "reviewer").pluck(:raw_name)).to eq([ "Tom Lane" ])
      expect(people.where(role: "author").pluck(:raw_name)).to eq([ "Dan Dev" ])
      expect(people.where(role: "committer").pluck(:raw_email)).to eq([ "fixture@example.com" ])
    end

    it "credits the committer as reviewer of a patch someone else authored" do
      sha = fixture_repo.commit(subject: "Forwarded change", body: "Author: Dan Dev <dan@example.com>\n")
      own = fixture_repo.commit(subject: "Own change", body: "Author: Fixture Committer <fixture@example.com>\n")

      importer.run!

      implied = Commit.find_by(sha: sha).commit_people.committer_sourced
      expect(implied.pluck(:role, :raw_email)).to eq([ [ "reviewer", "fixture@example.com" ] ])
      expect(Commit.find_by(sha: own).commit_people.committer_sourced).to be_empty
    end

    it "credits a differing git author when no trailer names an author" do
      pushed = fixture_repo.commit(subject: "Security fix", body: "Reviewed-by: Rita <rita@example.com>\n",
                                   author_name: "Dan Dev", author_email: "Dan@Example.com")
      credited = fixture_repo.commit(subject: "Credited", body: "Co-authored-by: Carol <carol@example.com>\n",
                                     author_name: "Dan Dev", author_email: "dan@example.com")
      own = fixture_repo.commit(subject: "Own", author_name: "fixture committer", author_email: "other@example.com")

      importer.run!

      authors = ->(sha) { Commit.find_by(sha: sha).commit_people.where(role: %w[author co_author]).pluck(:role, :raw_email) }
      expect(authors[pushed]).to eq([ [ "author", "dan@example.com" ] ])
      expect(authors[credited]).to eq([ [ "co_author", "carol@example.com" ], [ "co_author", "dan@example.com" ] ])
      expect(authors[own]).to be_empty
      expect(Commit.find_by(sha: pushed).commit_people.committer_sourced.pluck(:role)).to eq([ "reviewer" ])

      CommitPerson.where(role: "author").delete_all
      importer.reparse!
      expect(authors[pushed]).to eq([ [ "author", "dan@example.com" ] ])
      expect(authors[credited]).to eq([ [ "co_author", "carol@example.com" ], [ "co_author", "dan@example.com" ] ])
    end

    it "adds no git co-author off master or when a trailer names the git author" do
      fixture_repo.commit(subject: "base")
      fixture_repo.create_branch("REL_18_STABLE")
      fixture_repo.checkout("REL_18_STABLE")
      backport = fixture_repo.commit(subject: "Backport", body: "Author: Carol <carol@example.com>\n",
                                     author_name: "Dan Dev", author_email: "dan@example.com")
      fixture_repo.checkout("master")
      named = fixture_repo.commit(subject: "Named", body: "Author: Carol <carol@example.com>\nCo-authored-by: Dan Dev\n",
                                  author_name: "dev, dan", author_email: "dan@elsewhere.example")

      importer.run!

      [ backport, named ].each do |sha|
        expect(Commit.find_by(sha: sha).commit_people.where(raw_email: %w[dan@example.com dan@elsewhere.example])).to be_empty
      end
    end

    it "resolves person_id from an alias email" do
      person = create(:person)
      create(:alias, name: "Thomas Lane", email: "tgl@sss.pgh.pa.us", person: person)
      sha = fixture_repo.commit(subject: "x", body: "Reviewed-by: Tom Lane <tgl@sss.pgh.pa.us>\n")

      importer.run!

      row = Commit.find_by(sha: sha).commit_people.find_by(role: "reviewer")
      expect(row.person_id).to eq(person.id)
    end

    it "resolves person_id from an unambiguous name when no email is given" do
      person = create(:person)
      create(:alias, name: "Alexander Lakhin", email: "exclusion@gmail.com", person: person)
      sha = fixture_repo.commit(subject: "x", body: "Reported-by: Alexander Lakhin\n")

      importer.run!

      row = Commit.find_by(sha: sha).commit_people.find_by(role: "reported_by")
      expect(row.person_id).to eq(person.id)
    end

    it "leaves person_id NULL for an ambiguous name" do
      create(:alias, name: "Same Name", email: "one@example.com", person: create(:person))
      create(:alias, name: "Same Name", email: "two@example.com", person: create(:person))
      sha = fixture_repo.commit(subject: "x", body: "Reported-by: Same Name\n")

      importer.run!

      row = Commit.find_by(sha: sha).commit_people.find_by(role: "reported_by")
      expect(row.person_id).to be_nil
    end

    def person_named(name, email)
      person = create(:person)
      person.update!(default_alias: create(:alias, name: name, email: email, person: person))
      person
    end

    def resolved(body, role)
      sha = fixture_repo.commit(subject: "x", body: body)
      importer.run!
      Commit.find_by(sha: sha).commit_people.find_by(role: role).person_id
    end

    it "ignores a person that only has a stray alias with the name" do
      tom = person_named("Tom Lane", "tgl@x")
      amit = person_named("Amit Kapila", "amit@x")
      create(:alias, name: "Tom Lane", email: "amit@x", person: amit)

      expect(resolved("Reviewed-by: Tom Lane\n", "reviewer")).to eq(tom.id)
    end

    it "resolves a name in another order, with accents or punctuation" do
      kuroda = person_named("Kuroda, Hayato", "kuroda@x")
      paquier = person_named("Michael Paquier", "michael@x")

      expect(resolved("Reviewed-by: Hayato Kuroda\n", "reviewer")).to eq(kuroda.id)
      expect(resolved("Reported-by: Michaël Paquier\n", "reported_by")).to eq(paquier.id)
    end

    it "falls back to the name when the email is unknown" do
      person = person_named("Zsolt Parragi", "zsolt@percona.example")

      expect(resolved("Reported-by: Zsolt Parragi <zsolt@cybertec.example>\n", "reported_by")).to eq(person.id)
    end

    it "resolves through the person overrides" do
      person = person_named("Justin Pryzby", "pryzby@x")
      stub_const("CommitImport::PersonOverrides::EMAILS", { "pryzbi@x" => "pryzby@x" })
      stub_const("CommitImport::PersonOverrides::NAMES", { "justin prysby" => "pryzby@x" })

      expect(resolved("Reviewed-by: Justin Prysby\n", "reviewer")).to eq(person.id)
      expect(resolved("Reported-by: Someone Else <pryzbi@x>\n", "reported_by")).to eq(person.id)
    end

    it "links a commit to the topic of its Discussion message" do
      topic = create(:topic)
      create(:message, topic: topic, message_id: "abc-123@example.com")
      sha = fixture_repo.commit(subject: "x", body: "Discussion: https://postgr.es/m/abc-123@example.com\n")

      importer.run!

      commit = Commit.find_by(sha: sha)
      expect(commit.topics).to eq([ topic ])
      expect(commit.commit_topics.first.external_message_id).to eq("abc-123@example.com")
      expect(topic.reload.commit_count).to eq(1)
    end

    it "creates commit topic links for a commit with two Discussion trailers" do
      t1 = create(:topic)
      t2 = create(:topic)
      create(:message, topic: t1, message_id: "one@example.com")
      create(:message, topic: t2, message_id: "two@example.com")
      fixture_repo.commit(subject: "x", body: "Discussion: https://postgr.es/m/one@example.com\nDiscussion: https://postgr.es/m/two@example.com\n")

      importer.run!

      expect(TopicLink.where(kind: "commit").pluck(:topic_id, :other_topic_id)).to contain_exactly([ t1.id, t2.id ], [ t2.id, t1.id ])
    end

    it "creates a fixes link when a commit cites an earlier commit hash" do
      t1 = create(:topic)
      t2 = create(:topic)
      create(:message, topic: t1, message_id: "one@example.com")
      create(:message, topic: t2, message_id: "two@example.com")
      # fixed sha: an all-digit prefix is not taken for a hash
      first = fixture_repo.commit(subject: "x", body: "Discussion: https://postgr.es/m/one@example.com\n",
                                  files: { "src/backend/executor/execMain.c" => "a" })
      expect(first[0, 12]).to match(/[a-f]/)
      fixture_repo.commit(subject: "y", body: "Fixes #{first[0, 12]}.\nDiscussion: https://postgr.es/m/two@example.com\n")

      importer.run!

      expect(TopicLink.where(kind: "fixes").pluck(:topic_id, :other_topic_id, :direction))
        .to include([ t2.id, t1.id, "out" ], [ t1.id, t2.id, "in" ])
    end

    it "resolves a percent-encoded message id" do
      topic = create(:topic)
      create(:message, topic: topic, message_id: "CAD21AoA=abc@mail.gmail.com")
      sha = fixture_repo.commit(subject: "x", body: "Discussion: https://postgr.es/m/CAD21AoA%3Dabc%40mail.gmail.com\n")

      importer.run!

      expect(Commit.find_by(sha: sha).topics).to eq([ topic ])
    end

    it "keeps a literal + in a message id" do
      topic = create(:topic)
      create(:message, topic: topic, message_id: "CAN4CZFNka+2q3=-Dit+hr@mail.gmail.com")
      sha = fixture_repo.commit(
        subject: "x",
        body: "Discussion: https://postgr.es/m/CAN4CZFNka+2q3=-Dit+hr@mail.gmail.com\n"
      )

      importer.run!

      expect(Commit.find_by(sha: sha).topics).to eq([ topic ])
    end

    it "resolves a message id listed in the overrides" do
      stub_const("CommitImport::MessageIdOverrides::MAP", { "typo@x" => "real@x" })
      topic = create(:topic)
      create(:message, topic: topic, message_id: "real@x")
      sha = fixture_repo.commit(subject: "x", body: "Discussion: https://postgr.es/m/typo@x\n")

      importer.run!

      commit = Commit.find_by(sha: sha)
      expect(commit.topics).to eq([ topic ])
      expect(commit.unresolved_message_ids).to be_empty
    end

    it "records an unresolved message id" do
      sha = fixture_repo.commit(subject: "x", body: "Discussion: https://postgr.es/m/missing@example.com\n")

      importer.run!

      commit = Commit.find_by(sha: sha)
      expect(commit.topics).to be_empty
      expect(commit.unresolved_message_ids).to eq([ "missing@example.com" ])
    end

    it "honours the limit" do
      3.times { |i| fixture_repo.commit(subject: "commit #{i}") }

      importer(limit: 2).run!

      expect(Commit.count).to eq(2)
    end

    it "records the newest linked commit date on the topic" do
      topic = create(:topic)
      create(:message, topic: topic, message_id: "abc-123@example.com")
      body = "Discussion: https://postgr.es/m/abc-123@example.com\n"
      fixture_repo.commit(subject: "first", body: body, date: "2026-03-01T10:00:00+00:00")
      fixture_repo.commit(subject: "second", body: body, date: "2026-03-05T10:00:00+00:00")

      importer.run!

      expect(topic.reload.last_commit_at).to eq(Time.zone.parse("2026-03-05T10:00:00+00:00"))
    end

    it "leaves last_commit_at null for a topic no commit mentions" do
      topic = create(:topic)
      create(:message, topic: topic, message_id: "abc-123@example.com")
      fixture_repo.commit(subject: "x", body: "")

      importer.run!

      expect(topic.reload.last_commit_at).to be_nil
    end
  end

  describe "incremental runs" do
    it "does not re-import known commits" do
      fixture_repo.commit(subject: "first")
      importer.run!
      expect { importer.run! }.not_to change(Commit, :count)
    end

    it "imports commits added after the first run" do
      fixture_repo.commit(subject: "first")
      importer.run!
      second = fixture_repo.commit(subject: "second")

      importer.run!

      expect(Commit.find_by(sha: second)).to be_present
    end

    it "updates branch sets when a stable branch is cut" do
      sha = fixture_repo.commit(subject: "first")
      importer.run!
      expect(Commit.find_by(sha: sha).branches).to eq([ "master" ])

      fixture_repo.create_branch("REL_19_STABLE")
      importer.run!

      expect(Commit.find_by(sha: sha).branches).to contain_exactly("master", "REL_19_STABLE")
    end

    it "links a message that arrives after the commit" do
      sha = fixture_repo.commit(subject: "x", body: "Discussion: https://postgr.es/m/late@example.com\n")
      importer.run!
      expect(Commit.find_by(sha: sha).unresolved_message_ids).to eq([ "late@example.com" ])

      topic = create(:topic)
      create(:message, topic: topic, message_id: "late@example.com")
      importer.run!

      commit = Commit.find_by(sha: sha)
      expect(commit.topics).to eq([ topic ])
      expect(commit.unresolved_message_ids).to be_empty
      expect(topic.reload.commit_count).to eq(1)
    end

    it "sets last_commit_at when a message id resolves on a later run" do
      fixture_repo.commit(subject: "x", body: "Discussion: https://postgr.es/m/late@example.com\n",
                          date: "2026-03-07T10:00:00+00:00")
      importer.run!

      topic = create(:topic)
      create(:message, topic: topic, message_id: "late@example.com")
      importer.run!

      expect(topic.reload.last_commit_at).to eq(Time.zone.parse("2026-03-07T10:00:00+00:00"))
    end

    it "resolves people for recent commits on a later run" do
      sha = fixture_repo.commit(
        subject: "x", body: "Reviewed-by: Tom Lane <tgl@sss.pgh.pa.us>\n",
        date: 1.day.ago.iso8601
      )
      importer.run!
      expect(Commit.find_by(sha: sha).commit_people.find_by(role: "reviewer").person_id).to be_nil

      person = create(:person)
      create(:alias, name: "Tom Lane", email: "tgl@sss.pgh.pa.us", person: person)
      importer.run!

      expect(Commit.find_by(sha: sha).commit_people.find_by(role: "reviewer").person_id).to eq(person.id)
    end

    it "does not re-resolve people for old commits during a normal run" do
      sha = fixture_repo.commit(
        subject: "x", body: "Reviewed-by: Tom Lane <tgl@sss.pgh.pa.us>\n",
        date: 2.years.ago.iso8601
      )
      importer.run!
      person = create(:person)
      create(:alias, name: "Tom Lane", email: "tgl@sss.pgh.pa.us", person: person)

      importer.run!

      expect(Commit.find_by(sha: sha).commit_people.find_by(role: "reviewer").person_id).to be_nil
    end

    it "resolves old people when asked explicitly" do
      sha = fixture_repo.commit(
        subject: "x", body: "Reviewed-by: Tom Lane <tgl@sss.pgh.pa.us>\n",
        date: 2.years.ago.iso8601
      )
      importer.run!
      person = create(:person)
      create(:alias, name: "Tom Lane", email: "tgl@sss.pgh.pa.us", person: person)

      importer.relink_people!

      expect(Commit.find_by(sha: sha).commit_people.find_by(role: "reviewer").person_id).to eq(person.id)
    end

    it "drops the committer reviewer row when relinking shows the author is the committer" do
      sha = fixture_repo.commit(subject: "x", body: "Author: Other Name <other@example.com>\n")
      importer.run!
      commit = Commit.find_by(sha: sha)
      expect(commit.commit_people.committer_sourced.count).to eq(1)
      person = create(:person)
      create(:alias, name: "Other Name", email: "other@example.com", person: person)
      create(:alias, name: "Fixture Committer", email: "fixture@example.com", person: person)

      importer.relink_people!

      expect(commit.commit_people.committer_sourced).to be_empty
    end
  end

  describe "error handling" do
    it "aborts without writing partial rows when the repo path is unusable" do
      dir = File.join(@tmp, "junk")
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "stray.txt"), "x")
      broken = described_class.new(
        repository: CommitImport::Repository.new(path: dir), fetch: false
      )

      expect { broken.run! }.to raise_error(CommitImport::Error)
      expect(Commit.count).to eq(0)
    end

    it "keeps a topic's commit count correct if a later pass in run! raises" do
      topic = create(:topic)
      create(:message, topic: topic, message_id: "abc-123@example.com")
      fixture_repo.commit(subject: "x", body: "Discussion: https://postgr.es/m/abc-123@example.com\n")

      imp = importer
      allow(imp).to receive(:import_release_tags).and_raise("boom")

      expect { imp.run! }.to raise_error("boom")

      expect(topic.reload.commit_count).to eq(1)
    end
  end

  describe "#refresh_commit_aggregates" do
    it "counts trailer and llm links" do
      topic = create(:topic)
      create(:commit_topic, topic: topic, commit: create(:commit, committed_at: 3.days.ago))
      later = create(:commit, committed_at: 1.day.ago)
      create(:commit_topic, topic: topic, commit: later, source: "llm", confidence: 0.9)

      importer.send(:refresh_commit_aggregates, [ topic.id ])

      expect(topic.reload.commit_count).to eq(2)
      expect(topic.last_commit_at).to be_within(1.second).of(later.committed_at)
    end
  end

  describe "#reparse!" do
    it "recomputes the committer reviewer row" do
      sha = fixture_repo.commit(subject: "x", body: "Author: Dan Dev <dan@example.com>\n")
      importer.run!
      commit = Commit.find_by(sha: sha)
      commit.commit_people.committer_sourced.delete_all

      importer.reparse!

      expect(commit.commit_people.committer_sourced.count).to eq(1)
    end

    it "re-derives people and links from stored bodies" do
      topic = create(:topic)
      create(:message, topic: topic, message_id: "abc-123@example.com")
      body = "Reviewed-by: Tom Lane <tgl@sss.pgh.pa.us>\nDiscussion: https://postgr.es/m/abc-123@example.com\n"
      sha = fixture_repo.commit(subject: "x", body: body)
      importer.run!

      Commit.find_by(sha: sha).commit_people.delete_all
      CommitTopic.delete_all

      importer.reparse!

      commit = Commit.find_by(sha: sha)
      expect(commit.commit_people.where(role: "reviewer").count).to eq(1)
      expect(commit.topics).to eq([ topic ])
    end

    it "keeps llm-sourced people across a reparse" do
      sha = fixture_repo.commit(subject: "x", body: "Reviewed-by: Tom Lane <tgl@sss.pgh.pa.us>\n")
      importer.run!
      commit = Commit.find_by(sha: sha)
      commit.commit_people.create!(role: "author", raw_name: "Sender", source: "llm", confidence: 0.9)

      importer.reparse!

      expect(commit.commit_people.llm.where(role: "author").count).to eq(1)
      expect(commit.commit_people.parsed.where(role: "reviewer").count).to eq(1)
    end

    it "drops llm authors once the body has a parsed author" do
      sha = fixture_repo.commit(subject: "x", body: "Authors: Dan Dev <dan@example.com>\n")
      importer.run!
      commit = Commit.find_by(sha: sha)
      commit.commit_people.create!(role: "author", raw_name: "Sender", source: "llm", confidence: 0.9)
      commit.commit_people.create!(role: "reviewer", raw_name: "Rita", source: "llm", confidence: 0.9)

      importer.reparse!

      expect(commit.commit_people.where(role: "author").pluck(:source, :raw_name)).to eq([ [ "parsed", "Dan Dev" ] ])
      expect(commit.commit_people.llm.pluck(:role)).to eq([ "reviewer" ])
    end

    it "drops last_commit_at back to null when the trailer is gone" do
      topic = create(:topic)
      create(:message, topic: topic, message_id: "abc-123@example.com")
      fixture_repo.commit(subject: "x",
                          body: "Discussion: https://postgr.es/m/abc-123@example.com\n")
      importer.run!
      expect(topic.reload.last_commit_at).to be_present

      Commit.update_all(body: "")
      importer.reparse!

      expect(topic.reload.last_commit_at).to be_nil
    end
  end
end
