require "rails_helper"
require "tmpdir"

RSpec.describe "Public alias visibility across analysis writers and untrusted mail" do
  describe "AgenticReviewer#owner_name" do
    it "never leaks a bare-email account-only alias name and preserves real display names" do
      bare_person = create(:person)
      bare_user = create(:user, person: bare_person, username: "bareowner", verified_at: Time.current)
      bare_alias = create(:alias, user: bare_user, person: bare_person,
                          name: "bare.secret@corp.example", email: "bare.secret@corp.example", sender_count: 0)
      bare_person.update!(default_alias_id: bare_alias.id)
      bare_reviewer = AgenticReviewer.create!(user: bare_user, name: "bare-bot")

      expect(bare_reviewer.owner_name).to eq("bareowner")

      named_person = create(:person)
      named_user = create(:user, person: named_person, username: "namedowner", verified_at: Time.current)
      named_alias = create(:alias, user: named_user, person: named_person,
                           name: "Alice Reviewer", email: "alice.secret@corp.example", sender_count: 0)
      named_person.update!(default_alias_id: named_alias.id)
      named_reviewer = AgenticReviewer.create!(user: named_user, name: "named-bot")

      expect(named_reviewer.owner_name).to eq("Alice Reviewer")
    end
  end

  describe "Api::V1::CommitPageData::Credit" do
    it "uses safe_public_name and never matches fallback Unknown as an alias name" do
      person = create(:person)
      user = create(:user, person: person, username: nil, verified_at: Time.current)
      bare_private = create(:alias, user: user, person: person,
                            name: "secret.credit@corp.example", email: "secret.credit@corp.example", sender_count: 0)
      person.update!(default_alias_id: bare_private.id)

      commit = create(:commit)
      linked_row = CommitPerson.create!(commit: commit, person: person, role: "author", raw_name: nil, source: "parsed")
      unknown_row = CommitPerson.new(commit: commit, person: nil, role: "author", raw_name: "Unknown", source: "parsed")
      credit = Api::V1::CommitPageData::Credit.new("author", person, [ linked_row ])

      expect(credit.sort_key.first).not_to include("secret.credit@corp.example")
      expect(credit.same?(unknown_row)).to be(false)
    end
  end

  describe "analysis writers with an account-only primary alias" do
    let(:person) { create(:person) }
    let(:user) { create(:user, person: person, username: "devuser", verified_at: Time.current) }
    let(:public_alias) do
      create(:alias, :with_sent_messages, user: user, person: person,
             name: "Noname", email: "public.dev@example.com", created_at: 2.years.ago)
    end
    let(:bare_private_alias) do
      create(:alias, user: user, person: person,
             name: "dev.private@corp.example", email: "dev.private@corp.example",
             sender_count: 0, verified_at: Time.current, created_at: 1.day.ago)
    end
    let(:topic) { create(:topic, creator_alias: public_alias, title: "Analysis visibility thread") }

    before do
      person.update!(default_alias_id: bare_private_alias.id)
    end

    it "keeps Lineage::CommitterReviews.name, mirrored verdicts, ThreadPresenter, and CommitLineageData free of bare-email private aliases" do
      trusted_alias = create(:alias, :with_sent_messages, user: user, person: person,
                             name: "Archive", email: "archive.dev@example.com", created_at: 3.years.ago)
      commit = create(:commit, sha: "a" * 40, subject: "Reviewed commit", committed_at: 1.day.ago)
      message = create(:message, topic: topic, sender: trusted_alias, trusted_author: true)
      CommitTopic.create!(commit: commit, topic: topic, source: "trailer")

      parsed_row = CommitPerson.create!(commit: commit, person: person, role: "reviewer", raw_name: nil, source: "parsed")
      expect(Lineage::CommitterReviews.name(parsed_row)).to eq("Archive")

      committer_row = CommitPerson.create!(commit: commit, person: person, role: "reviewer",
                                           raw_name: nil, source: CommitterReviewer::SOURCE)
      expect(Lineage::CommitterReviews.name(committer_row)).to eq("Archive")

      run = PatchsetRun.create!(topic: topic, status: "done", mode: "full", prompt_version: "v1")
      verdict = CommitVerdict.create!(patchset_run: run, topic: topic, commit: commit, verdict: "as_is",
                                      confidence: 0.9, source_message_id: message.id, origin: "trailer", reviews: [])
      Lineage::CommitterReviews.mirror([ verdict ], write: true)
      expect(verdict.reload.reviews.map { |r| r["reviewer"] }).to eq([ "Archive" ])
      expect(verdict.reviews.to_json).not_to include("dev.private@corp.example")

      presenter = Lineage::ThreadPresenter.new(topic, ordinals: { message.id => 1 })
      expect(presenter.verdicts.first[:reviews].map { |r| r["reviewer"] }).to eq([ "Archive" ])
      expect(presenter.verdicts.first[:reviews].to_json).not_to include("dev.private@corp.example")

      lineage_data = Api::V1::CommitLineageData.new(topic, [ commit ])
      expect(lineage_data.verdict(sha: commit.sha, commit_ids: [ commit.id ])[:reviews].map { |r| r["reviewer"] })
        .to eq([ "Archive" ])
      expect(lineage_data.verdict(sha: commit.sha, commit_ids: [ commit.id ])[:reviews].to_json)
        .not_to include("dev.private@corp.example")

      # When person has no trusted alias at all (only bare-email account-only alias and no username)
      no_name_person = create(:person)
      no_name_user = create(:user, person: no_name_person, username: nil, verified_at: Time.current)
      no_name_private = create(:alias, user: no_name_user, person: no_name_person,
                               name: "hidden.committer@corp.example", email: "hidden.committer@corp.example", sender_count: 0)
      no_name_person.update!(default_alias_id: no_name_private.id)

      commit2 = create(:commit, sha: "c" * 40, subject: "Nameless reviewed commit", committed_at: 1.day.ago)
      CommitTopic.create!(commit: commit2, topic: topic, source: "trailer")
      nameless_row = CommitPerson.create!(commit: commit2, person: no_name_person, role: "reviewer",
                                          raw_name: nil, source: CommitterReviewer::SOURCE)
      expect(Lineage::CommitterReviews.name(nameless_row)).to be_nil

      verdict2 = CommitVerdict.create!(patchset_run: run, topic: topic, commit: commit2, verdict: "as_is",
                                       confidence: 0.9, source_message_id: message.id, origin: "trailer", reviews: [])
      Lineage::CommitterReviews.mirror([ verdict2 ], write: true)
      expect(verdict2.reload.reviews).to eq([])
      expect(Lineage::ThreadPresenter.new(topic, ordinals: { message.id => 1 }).verdicts.to_json)
        .not_to include("hidden.committer@corp.example")
      expect(Api::V1::CommitLineageData.new(topic, [ commit2 ]).verdict(sha: commit2.sha, commit_ids: [ commit2.id ])[:reviews].to_json)
        .not_to include("hidden.committer@corp.example")
    end

    it "keeps the public label from a nameless parsed trailer through BundleWriter, ResultIngestor, ThreadPresenter, and CommitLineageData" do
      trailer_user = create(:user, username: "trailerdev", verified_at: Time.current)
      private_alias = create(:alias, user: trailer_user, person: trailer_user.person,
                             name: "trailer.private@example.org", email: "trailer.private@example.org", sender_count: 0)
      archive_alias = create(:alias, :with_sent_messages, user: trailer_user, person: trailer_user.person,
                             name: "Archive", email: "trailer.public@example.org")
      trailer_user.person.update!(default_alias: private_alias)

      trailer_topic = create(:topic, creator_alias: archive_alias, title: "Nameless trailer topic")
      create(:message, topic: trailer_topic, sender: archive_alias, trusted_author: true)
      trailer_commit = create(:commit, sha: "d" * 40, subject: "Nameless trailer commit",
                              body: "Reviewed-by: #{archive_alias.email}", committed_at: 1.day.ago)
      CommitTopic.create!(commit: trailer_commit, topic: trailer_topic, source: "trailer")

      parsed = CommitImport::TrailerParser.new(subject: trailer_commit.subject, body: trailer_commit.body).people.first
      expect(parsed.name).to be_nil
      CommitPerson.create!(commit: trailer_commit, role: parsed.role, source: "parsed",
                           person: trailer_user.person, raw_name: parsed.name, raw_email: parsed.email)

      run = PatchsetRun.create!(topic: trailer_topic, status: "running", mode: "full", prompt_version: "v1")
      Dir.mktmpdir do |dir|
        index = Lineage::BundleWriter.new(
          run: run, topic: trailer_topic, candidates: [ { commit: trailer_commit, origin: "trailer" } ], mode: "full"
        ).call(dir)
        result_path = File.join(dir, "result.json")
        File.write(
          result_path,
          { story: [ "Done" ], lineage: [], verdicts: [ { sha: trailer_commit.sha, confidence: 1, verdict: "from_discussion", evidence: "e", reviews: [] } ] }.to_json
        )
        Lineage::ResultIngestor.new(run: run, index: index, mode: "full").call(result_path)
      end

      trailer_user.person.update!(default_alias: archive_alias)
      expected = { "source" => "trailer", "reviewer" => "Archive" }
      expect(run.reload.verdicts.sole.reviews.sole).to include(expected)
      expect(run.verdicts.sole.reviews.to_json).not_to include(private_alias.email)
      expect(Lineage::ThreadPresenter.new(trailer_topic, ordinals: {}).verdicts.sole[:reviews].sole).to include(expected)
      expect(Api::V1::CommitLineageData.new(trailer_topic, [ trailer_commit ])
               .verdict(commit_ids: [ trailer_commit.id ], sha: trailer_commit.sha)[:reviews].sole).to include(expected)
    end

    it "keeps Lineage::ResultIngestor#sender_of and #named_person free of account-only emails" do
      noname_msg = create(:message, topic: topic, sender: public_alias, trusted_author: true)
      run = PatchsetRun.create!(topic: topic, status: "running", mode: "full", prompt_version: "v1")
      ingestor = Lineage::ResultIngestor.new(run: run, index: {})

      sender_credit = ingestor.send(:sender_of, noname_msg)
      expect(sender_credit[:raw_name]).not_to include("dev.private@corp.example")
      expect(sender_credit[:raw_email]).to eq(public_alias.email)

      # Real-name account-only primary alias: matches by real name, stores public email
      real_private = create(:alias, user: user, person: person,
                            name: "Pat Real Name", email: "pat.real.private@corp.example",
                            sender_count: 0, verified_at: Time.current)
      person.update!(default_alias_id: real_private.id)
      ingestor2 = Lineage::ResultIngestor.new(run: run, index: {})

      named = ingestor2.send(:named_person, "Pat Real Name", topic.id, Time.current)
      expect(named[:person_id]).to eq(person.id)
      expect(named[:raw_name]).to eq("Pat Real Name")
      expect(named[:raw_email]).to eq(public_alias.email)
      expect(named[:raw_email]).not_to include("pat.real.private@corp.example")
    end

    it "keeps all LLM bundle writers free of bare-email account-only alias names" do
      msg = create(:message, topic: topic, sender: public_alias, is_patch_submission: true, trusted_author: true, body: "Patch body")
      run = PatchsetRun.create!(topic: topic, status: "running", mode: "full", prompt_version: "v1")

      Dir.mktmpdir do |dir|
        classify_dir = File.join(dir, "classify")
        Classify::BundleWriter.new(topic: topic).write(classify_dir)
        expect(File.read(File.join(classify_dir, "prompt.md"))).not_to include("dev.private@corp.example")

        triage_dir = File.join(dir, "triage")
        Triage::BundleWriter.new(topic: topic).write(triage_dir)
        triage_msg = File.read(File.join(triage_dir, "messages", "001-#{msg.id}.md"))
        expect(triage_msg).not_to include("dev.private@corp.example")

        lineage_dir = File.join(dir, "lineage")
        FileUtils.mkdir_p(lineage_dir)
        patchset = Lineage::PatchsetEnumerator::Patchset.new(ordinal: 1, message: msg, files: [], parsed: nil, parse_error: nil, nocfbot: false)
        Lineage::JobBundle.new(
          run: run, topic: topic, patchsets: [ patchset ], candidates: [], pairs: [],
          branches: {}, previous: nil, mode: "full"
        ).write(lineage_dir)
        expect(File.read(File.join(lineage_dir, "index.json"))).not_to include("dev.private@corp.example")
        expect(File.read(File.join(lineage_dir, "messages", "001.txt"))).not_to include("dev.private@corp.example")

        other_topic = create(:topic, title: "Partner thread")
        commit = create(:commit, sha: "b" * 40, subject: "Shared commit", committed_at: 1.day.ago)
        CommitTopic.create!(commit: commit, topic: topic, source: "trailer")
        CommitTopic.create!(commit: commit, topic: other_topic, source: "trailer")
        other_threads = Lineage::OtherThreads.new(other_topic).call([ commit ])
        expect(other_threads.to_json).not_to include("dev.private@corp.example")
      end
    end
  end

  describe "untrusted mail name stability (EmailIngestor)" do
    let(:list) { create(:mailing_list) }
    let(:api_context) { Api::V1::Context.new(user: nil, token: nil, base_url: "https://hackorum.example") }

    def raw_mail(id:, from:, to: "list@example.com", cc: nil, date: Time.utc(2020, 1, 1))
      headers = [
        "Message-ID: <#{id}>",
        "From: #{from}",
        "To: #{to}",
        ("Cc: #{cc}" if cc),
        "Date: #{date.rfc2822}",
        "Subject: Untrusted stability test"
      ].compact
      "#{headers.join("\n")}\n\nBody text.\n"
    end

    def ingest_untrusted(from:, id:, to: "list@example.com", cc: nil, date: Time.utc(2020, 1, 1))
      EmailIngestor.new.ingest_raw(raw_mail(id: id, from: from, to: to, cc: cc, date: date), mailing_list: list, trusted_author: false)
    end

    def shown_names(person)
      plain = Person.find(person.id)
      preloaded = Person.preload(Api::V1::PersonSerializer::PRELOAD).find(person.id)
      Person.preload_public_visibility([ preloaded ])
      [
        plain.display_name,
        preloaded.display_name,
        Api::V1::PersonSerializer.new(preloaded, api_context).brief[:name]
      ]
    end

    def deliver_untrusted(header:, target:, id:)
      case header
      when :from
        ingest_untrusted(id: id, from: target)
      when :to
        ingest_untrusted(id: id, from: "other@example.com", to: target)
      when :cc
        ingest_untrusted(id: id, from: "other@example.com", cc: target)
      end
    end

    %i[from to cc].each do |header|
      it "keeps mention-only nil-default shown name and default_alias_id stable on untrusted #{header}" do
        person = create(:person)
        mentioned = create(:alias, person: person, name: "Original Mentioned", email: "m-#{header}@example.com",
                           sender_count: 0, created_at: 2.years.ago)
        Mention.create!(message: create(:message, trusted_author: true), alias: mentioned, person: person)
        person.update_columns(default_alias_id: nil)

        expect(shown_names(person)).to eq([ "Original Mentioned" ] * 3)
        deliver_untrusted(header: header, target: "Spoofed #{header} <#{mentioned.email}>", id: "u-m-#{header}@example.com")
        expect(person.reload.default_alias_id).to be_nil
        expect(shown_names(person)).to eq([ "Original Mentioned" ] * 3)
      end

      it "keeps bare-email default with older unused alias stable on untrusted #{header}" do
        person = create(:person)
        user = create(:user, person: person, username: "usera_#{header}", verified_at: Time.current)
        older_unused = create(:alias, person: person, name: "Older Unused", email: "old-a-#{header}@example.com",
                              sender_count: 0, created_at: 5.years.ago)
        trusted = create(:alias, person: person, name: "Trusted Name", email: "trusted-a-#{header}@example.com",
                         sender_count: 0, created_at: 1.year.ago)
        Mention.create!(message: create(:message, trusted_author: true), alias: trusted, person: person)
        bare_default = create(:alias, user: user, person: person, name: "private-a-#{header}@corp.example",
                              email: "private-a-#{header}@corp.example", sender_count: 0, created_at: 1.day.ago)
        person.update!(default_alias_id: bare_default.id)

        expect(shown_names(person)).to eq([ "Trusted Name" ] * 3)
        deliver_untrusted(header: header, target: "#{older_unused.name} <#{older_unused.email}>", id: "u-oa-#{header}@example.com")
        expect(person.reload.default_alias_id).to eq(bare_default.id)
        expect(shown_names(person)).to eq([ "Trusted Name" ] * 3)
      end

      it "keeps nil-default with older unused alias stable on untrusted #{header}" do
        person = create(:person)
        older_unused = create(:alias, person: person, name: "Older Unused B", email: "old-b-#{header}@example.com",
                              sender_count: 0, created_at: 5.years.ago)
        trusted = create(:alias, person: person, name: "Trusted Name B", email: "trusted-b-#{header}@example.com",
                         sender_count: 0, created_at: 1.year.ago)
        Mention.create!(message: create(:message, trusted_author: true), alias: trusted, person: person)
        person.update_columns(default_alias_id: nil)

        expect(shown_names(person)).to eq([ "Trusted Name B" ] * 3)
        deliver_untrusted(header: header, target: "#{older_unused.name} <#{older_unused.email}>", id: "u-ob-#{header}@example.com")
        expect(person.reload.default_alias_id).to be_nil
        expect(shown_names(person)).to eq([ "Trusted Name B" ] * 3)
      end

      it "keeps credit-only username stable on first untrusted #{header}" do
        person = create(:person)
        user = create(:user, person: person, username: "creditdev_#{header}", verified_at: Time.current)
        private_al = create(:alias, user: user, person: person, name: "creditdev-#{header}@corp.example",
                            email: "creditdev-#{header}@corp.example", sender_count: 0)
        person.update!(default_alias_id: private_al.id)
        CommitPerson.create!(commit: create(:commit), person: person, role: "author", raw_name: "Credit Dev", source: "parsed")

        expect(shown_names(person)).to eq([ "creditdev_#{header}" ] * 3)
        deliver_untrusted(header: header, target: "Hijacked #{header} <#{private_al.email}>", id: "u-cr-#{header}@example.com")
        expect(person.reload.default_alias_id).to eq(private_al.id)
        expect(shown_names(person)).to eq([ "creditdev_#{header}" ] * 3)
      end
    end

    it "keeps an untrusted-only bare-email archive sender's address as their display name across repeated untrusted mails" do
      first_msg = ingest_untrusted(id: "u-bare-1@example.com", from: '"bare.sender@example.com" <bare.sender@example.com>')
      person = first_msg.sender_person

      expect(shown_names(person)).to eq([ "bare.sender@example.com" ] * 3)

      ingest_untrusted(id: "u-bare-2@example.com", from: "Different Name <bare.sender@example.com>")
      expect(shown_names(person)).to eq([ "bare.sender@example.com" ] * 3)
    end
  end

  describe "Person.preload_public_visibility" do
    it "populates every separately loaded copy of the same person with zero post-preload queries" do
      person = create(:person)
      user = create(:user, person: person, username: "dupcopy", verified_at: Time.current)
      create(:alias, :with_sent_messages, person: person, user: user, name: "Posted", email: "posted.dup@example.com")
      main = create(:alias, person: person, user: user, name: "main.dup@corp.example", email: "main.dup@corp.example", sender_count: 0)
      person.update!(default_alias_id: main.id)

      copies = Array.new(2) { Person.includes(:default_alias).find(person.id) }
      Person.preload_public_visibility(copies)

      queries = 0
      counter = ->(*, payload) { queries += 1 unless payload[:name] == "SCHEMA" }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        copies.each { |copy| [ copy.display_name, copy.public_email, copy.public_profile_param, copy.avatar_alias ] }
      end
      expect(queries).to eq(0)
    end
  end

  describe "account-only primary alias kept hidden across git matching, archive claim/merge, and secondary mail/CC" do
    let(:list) { create(:mailing_list) }

    it "keeps default_alias intact while hiding account-only email after CommitImport::Importer name match" do
      person = create(:person)
      user = create(:user, person: person, username: "gitmatcher", verified_at: Time.current)
      private_al = create(:alias, user: user, person: person,
                          name: "Unique Git Matcher", email: "gitmatcher.private@corp.example",
                          sender_count: 0, verified_at: Time.current)
      person.update!(default_alias_id: private_al.id)

      importer = CommitImport::Importer.new(repository: Object.new, fetch: false)
      entries = [ { role: "author", raw_name: "Unique Git Matcher", raw_email: nil } ]
      importer.send(:resolve_person_ids, entries)
      expect(entries.sole[:person_id]).to eq(person.id)

      CommitPerson.create!(commit: create(:commit), person: person, role: "author", raw_name: "Unique Git Matcher", source: "parsed")
      expect(person.reload.default_alias_id).to eq(private_al.id)
      expect(person.public_profile?).to be(true)
      expect(person.display_name).to eq("Unique Git Matcher")
      expect(person.public_email).to be_nil
      expect(person.public_profile_param).to eq(person.id.to_s)
      expect(Person.find_public_by_email(private_al.email)).to be_nil
    end

    it "keeps account-only primary email hidden after absorbing an archive person and after secondary-address mail/CC ingestion" do
      person = create(:person)
      user = create(:user, person: person, username: "claimer", verified_at: Time.current)
      private_al = create(:alias, user: user, person: person,
                          name: "Claimer Real", email: "claimer.private@corp.example",
                          sender_count: 0, verified_at: Time.current)
      person.update!(default_alias_id: private_al.id)

      archive_person = create(:person)
      archive_alias = create(:alias, :with_sent_messages, person: archive_person,
                             name: "Claimer Archive", email: "claimer.archive@example.com")
      person.absorb!(archive_person)

      expect(person.reload.default_alias_id).to eq(private_al.id)
      expect(person.display_name).to eq("Claimer Real")
      expect(person.public_email).to eq(archive_alias.email)
      expect(Person.find_public_by_email(private_al.email)).to be_nil
      expect(Person.find_public_by_email(archive_alias.email)).to eq(person)

      # Secondary-address CC ingestion on an otherwise account-only user
      cc_person = create(:person)
      cc_user = create(:user, person: cc_person, username: "ccuser", verified_at: Time.current)
      cc_primary = create(:alias, user: cc_user, person: cc_person,
                          name: "CC Primary", email: "cc.primary.private@corp.example",
                          sender_count: 0, verified_at: Time.current)
      cc_secondary = create(:alias, user: cc_user, person: cc_person,
                            name: "CC Secondary", email: "cc.secondary@example.com",
                            sender_count: 0, verified_at: Time.current)
      cc_person.update!(default_alias_id: cc_primary.id)

      raw = "Message-ID: <cc-ingest@example.com>\nFrom: Someone <someone@example.com>\nTo: list@example.com\nCc: CC Secondary <cc.secondary@example.com>\nDate: Mon, 01 Jan 2024 12:00:00 +0000\nSubject: CC test\n\nHi.\n"
      EmailIngestor.new.ingest_raw(raw, mailing_list: list, trusted_author: true)

      expect(cc_person.reload.default_alias_id).to eq(cc_primary.id)
      expect(cc_person.public_profile?).to be(true)
      expect(cc_person.display_name).to eq("CC Primary")
      expect(cc_person.public_email).to eq(cc_secondary.email)
      expect(Person.find_public_by_email(cc_primary.email)).to be_nil
      expect(Person.find_public_by_email(cc_secondary.email)).to eq(cc_person)
    end
  end
end
