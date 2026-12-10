require "rails_helper"

RSpec.describe TopicMergeService do
  let(:admin_user) { create(:user, admin: true) }
  let(:source_topic) { create(:topic, :with_messages) }
  let(:target_topic) { create(:topic, :with_messages) }

  describe "#call" do
    subject(:service) do
      described_class.new(
        source_topic: source_topic,
        target_topic: target_topic,
        merged_by: admin_user,
        merge_reason: "Test merge"
      )
    end

    it "locks bug states before classification states" do
      create(:bug_state, topic: source_topic)
      create(:classification_state, topic: source_topic)
      create(:classification_state, topic: target_topic)
      locks = []
      sub = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        locks << payload[:sql][/FROM "(\w+)"/, 1] if payload[:sql].include?("FOR UPDATE") && payload[:sql].match?(/bug_states|classification_states/)
      end
      service.call
      ActiveSupport::Notifications.unsubscribe(sub)
      expect(locks.index("bug_states")).to be < locks.index("classification_states")
    end

    it "copies the source mailing lists to the target" do
      list = create(:mailing_list)
      TopicMailingList.create!(topic: source_topic, mailing_list: list)

      service.call

      expect(target_topic.reload.mailing_lists).to include(list)
    end

    describe "triage" do
      before { Triage::Setup.call! }

      def triage_notes(topic)
        Note.where(topic_id: topic.id, author_id: Triage.bot_user_id)
      end

      it "gives a target without triage the source's run and note" do
        run = create(:triage_run, topic: source_topic)
        Triage::BotNote.new(source_topic).write!(tags: %w[reproduced], text: "x")

        service.call

        expect(triage_notes(target_topic).count).to eq(1)
        expect(TriageRun.current(target_topic.id)).to eq(run)
      end

      it "leaves no triage note on a held target" do
        create(:triage_run, topic: target_topic, held: "security")
        create(:triage_hold, topic: target_topic)
        create(:triage_run, topic: source_topic)
        Triage::BotNote.new(source_topic).write!(tags: %w[reproduced], text: "x")

        service.call

        expect(triage_notes(target_topic).count).to eq(0)
      end

      describe "dismissals" do
        let(:third) { create(:topic) }

        def commit_pairs(commit)
          TopicLink.where(kind: "commit", ref_id: commit.id).pluck(:topic_id, :other_topic_id)
        end

        it "drops a triage link of the source to a commit the target removed, and keeps trailer and llm links" do
          removed, trailer, llm = create_list(:commit, 3)
          create(:commit_topic, commit: removed, topic: source_topic, source: "triage", confidence: 1.0)
          create(:commit_topic, commit: removed, topic: third, source: "trailer")
          create(:commit_topic, commit: trailer, topic: source_topic, source: "trailer")
          create(:commit_topic, commit: llm, topic: source_topic, source: "llm", confidence: 0.7)
          [ removed, trailer, llm ].each { |c| TriageDismissal.create!(topic: target_topic, commit: c) }
          TopicLinks.sync_commits!([ removed.id ])

          service.call

          expect(CommitTopic.where(topic_id: target_topic.id).pluck(:commit_id, :source))
            .to contain_exactly([ trailer.id, "trailer" ], [ llm.id, "llm" ])
          expect(TriageDismissal.commit_dismissed?(target_topic.id, removed.id)).to be(true)
          expect(target_topic.reload.commit_count).to eq(2)
          expect(commit_pairs(removed)).to be_empty
        end

        it "drops the target's own triage link to a commit the source removed" do
          commit = create(:commit)
          create(:commit_topic, commit: commit, topic: target_topic, source: "triage", confidence: 1.0)
          create(:commit_topic, commit: commit, topic: third, source: "trailer")
          TriageDismissal.create!(topic: source_topic, commit: commit)
          TopicLinks.sync_commits!([ commit.id ])

          service.call

          expect(CommitTopic.where(commit: commit).pluck(:topic_id)).to eq([ third.id ])
          expect(TriageDismissal.where(commit: commit).pluck(:topic_id)).to eq([ target_topic.id ])
          expect(target_topic.reload.commit_count).to eq(0)
          expect(commit_pairs(commit)).to be_empty
        end

        [ "with", "without" ].each do |kind|
          it "drops the target's same-bug link to a thread the source unlinked, target #{kind} triage" do
            create(:triage_run, topic: source_topic)
            create(:triage_run, topic: target_topic) if kind == "with"
            kept = create(:topic)
            TriageLink.upsert_pair!(target_topic.id, third.id, evidence: "same_fix", source: "server")
            TriageLink.upsert_pair!(target_topic.id, kept.id, evidence: "judged", source: "agent")
            Triage::Dismissals.dismiss_link!(source_topic.id, third.id, by: admin_user)

            service.call

            expect(TriageLink.all.map { |l| l.other(target_topic.id) }).to eq([ kept.id ])
            expect(TriageDismissal.link_dismissed?(target_topic.id, third.id)).to be(true)
          end
        end
      end
    end

    describe "hidden_by_default" do
      def post_to(topic, list)
        MessageMailingList.create!(message: topic.messages.first, mailing_list: list)
      end

      let(:hidden_list) { create(:mailing_list, hidden_by_default: true) }
      let(:shown_list) { create(:mailing_list) }

      it "keeps a shown target shown when the source is hidden" do
        post_to(source_topic, hidden_list)
        post_to(target_topic, shown_list)

        service.call

        expect(target_topic.reload.hidden_by_default).to be(false)
      end

      it "shows a hidden target when the source is shown" do
        post_to(source_topic, shown_list)
        post_to(target_topic, hidden_list)
        expect(target_topic.reload.hidden_by_default).to be(true)

        service.call

        expect(target_topic.reload.hidden_by_default).to be(false)
      end
    end

    it "moves the source slug to a target without one" do
      source_topic.update!(slug: "my-feature")

      service.call

      expect(source_topic.reload.slug).to be_nil
      expect(target_topic.reload.slug).to eq("my-feature")
    end

    it "keeps the target slug and drops the source one" do
      source_topic.update!(slug: "src")
      target_topic.update!(slug: "dst")

      service.call

      expect(source_topic.reload.slug).to be_nil
      expect(target_topic.reload.slug).to eq("dst")
    end

    it "returns a successful result" do
      result = service.call
      expect(result.success?).to be true
      expect(result.topic_merge).to be_persisted
    end

    it "creates a TopicMerge audit record" do
      expect { service.call }.to change(TopicMerge, :count).by(1)

      topic_merge = TopicMerge.last
      expect(topic_merge.source_topic).to eq(source_topic)
      expect(topic_merge.target_topic).to eq(target_topic)
      expect(topic_merge.merged_by).to eq(admin_user)
      expect(topic_merge.merge_reason).to eq("Test merge")
    end

    it "creates MessageMove records for all source messages" do
      source_message_count = source_topic.messages.count
      expect(source_message_count).to be > 0

      service.call

      topic_merge = TopicMerge.last
      expect(topic_merge.message_moves.count).to eq(source_message_count)
    end

    it "moves all messages to the target topic" do
      original_source_count = source_topic.messages.count
      original_target_count = target_topic.messages.count

      service.call

      expect(source_topic.reload.messages.count).to eq(0)
      expect(target_topic.reload.messages.count).to eq(original_source_count + original_target_count)
    end

    it "marks the source topic as merged" do
      service.call

      source_topic.reload
      expect(source_topic.merged?).to be true
      expect(source_topic.merged_into_topic).to eq(target_topic)
    end

    it "recalculates target topic participants" do
      service.call

      target_topic.reload
      expect(target_topic.participant_count).to be > 0
      expect(target_topic.message_count).to be > 0
    end

    it "leaves no participants or counts on the source" do
      service.call

      source_topic.reload
      expect(source_topic.topic_participants).to be_empty
      expect(source_topic.slice(:message_count, :participant_count, :last_message_id))
        .to eq("message_count" => 0, "participant_count" => 0, "last_message_id" => nil)
    end

    context "validation errors" do
      it "fails when merging topic into itself" do
        service = described_class.new(
          source_topic: source_topic,
          target_topic: source_topic,
          merged_by: admin_user
        )

        result = service.call
        expect(result.success?).to be false
        expect(result.error).to include("itself")
      end

      it "fails when source topic is already merged" do
        source_topic.update!(merged_into_topic: create(:topic))

        result = service.call
        expect(result.success?).to be false
        expect(result.error).to include("already been merged")
      end

      it "fails when target topic is merged" do
        target_topic.update!(merged_into_topic: create(:topic))

        result = service.call
        expect(result.success?).to be false
        expect(result.error).to include("merged into another")
      end

      it "fails when a target loaded earlier got merged meanwhile" do
        stale_target = Topic.find(target_topic.id)
        described_class.new(source_topic: target_topic, target_topic: create(:topic, :with_messages),
                            merged_by: admin_user).call

        result = described_class.new(source_topic: source_topic, target_topic: stale_target,
                                     merged_by: admin_user).call

        expect(result.success?).to be false
        expect(result.error).to include("merged into another")
        expect(source_topic.reload.merged?).to be false
      end

      it "fails when user is not an admin" do
        regular_user = create(:user, admin: false)
        service = described_class.new(
          source_topic: source_topic,
          target_topic: target_topic,
          merged_by: regular_user
        )

        result = service.call
        expect(result.success?).to be false
        expect(result.error).to include("admin")
      end
    end

    context "with drafts" do
      it "moves drafts to the target topic" do
        draft = create(:outgoing_draft, topic: source_topic)

        service.call

        expect(draft.reload.topic).to eq(target_topic)
      end
    end

    context "with topic ignores" do
      let(:user) { create(:user) }

      it "moves an ignore to the target" do
        create(:topic_ignore, user: user, topic: source_topic)

        service.call

        expect(TopicIgnore.where(user: user).pluck(:topic_id)).to eq([ target_topic.id ])
      end

      it "deduplicates when both topics are ignored" do
        create(:topic_ignore, user: user, topic: source_topic)
        create(:topic_ignore, user: user, topic: target_topic)

        service.call

        expect(TopicIgnore.where(user: user).pluck(:topic_id)).to eq([ target_topic.id ])
      end

      it "drops the ignore when the user stars the target" do
        create(:topic_ignore, user: user, topic: source_topic)
        create(:topic_star, user: user, topic: target_topic)

        service.call

        expect(TopicIgnore.where(user: user)).to be_empty
      end
    end

    context "with commit links" do
      let(:commit) { create(:commit, committed_at: 2.days.ago) }

      it "moves links and refreshes the commit aggregates" do
        create(:commit_topic, commit: commit, topic: source_topic)

        service.call

        expect(CommitTopic.where(commit: commit).pluck(:topic_id)).to eq([ target_topic.id ])
        target_topic.reload
        expect(target_topic.commit_count).to eq(1)
        expect(target_topic.last_commit_at).to be_within(1.second).of(commit.committed_at)
        expect(source_topic.reload.commit_count).to eq(0)
      end

      it "keeps one link per commit, preferring the trailer one" do
        create(:commit_topic, commit: commit, topic: source_topic, source: "trailer", external_message_id: "src@x")
        create(:commit_topic, commit: commit, topic: target_topic, source: "llm", external_message_id: nil)

        service.call

        links = CommitTopic.where(commit: commit)
        expect(links.pluck(:topic_id, :source, :external_message_id)).to eq([ [ target_topic.id, "trailer", "src@x" ] ])
        expect(target_topic.reload.commit_count).to eq(1)
      end

      it "prefers a triage link over an llm one, and a trailer link over a triage one" do
        create(:commit_topic, commit: commit, topic: source_topic, source: "triage", confidence: 1.0)
        create(:commit_topic, commit: commit, topic: target_topic, source: "llm", confidence: 0.7)
        other = create(:commit)
        create(:commit_topic, commit: other, topic: source_topic, source: "triage", confidence: 1.0)
        create(:commit_topic, commit: other, topic: target_topic, source: "trailer", external_message_id: "t@x", confidence: nil)

        service.call

        expect(CommitTopic.where(commit: commit).pluck(:topic_id, :source, :confidence)).to eq([ [ target_topic.id, "triage", 1.0 ] ])
        expect(CommitTopic.where(commit: other).pluck(:topic_id, :source, :external_message_id)).to eq([ [ target_topic.id, "trailer", "t@x" ] ])
      end

      it "leaves no topic links pointing at the source" do
        third = create(:topic)
        [ source_topic, target_topic, third ].each { |t| create(:commit_topic, commit: commit, topic: t) }
        TopicLinks.sync_commits!([ commit.id ])

        service.call

        expect(TopicLink.where(topic_id: source_topic.id).or(TopicLink.where(other_topic_id: source_topic.id))).to be_empty
        expect(TopicLink.where(topic_id: target_topic.id, other_topic_id: third.id)).to exist
      end

      it "keeps inbound fixes links from third threads, pointing at the target" do
        third = create(:topic)
        referenced = create(:commit, sha: "aaaa1111bbbb2222cccc3333dddd4444eeee5555")
        referrer = create(:commit, body: "Oversight in commit aaaa1111bbbb.")
        create(:commit_topic, commit: referenced, topic: source_topic)
        create(:commit_topic, commit: referrer, topic: third)
        TopicLinks.sync_fixes!([ referrer.id ])
        expect(TopicLink.where(kind: "fixes", topic_id: third.id, other_topic_id: source_topic.id)).to exist

        service.call

        expect(TopicLink.where(kind: "fixes").pluck(:topic_id, :other_topic_id, :direction))
          .to contain_exactly([ third.id, target_topic.id, "out" ], [ target_topic.id, third.id, "in" ])
      end

      it "repoints mention links to the target" do
        third = create(:topic)
        msg = create(:message, topic: source_topic)
        TopicLinks.link!(source_topic, third, kind: "mention", ref: msg, direction: "out")

        service.call

        expect(TopicLink.where(kind: "mention").pluck(:topic_id, :other_topic_id, :direction))
          .to contain_exactly([ target_topic.id, third.id, "out" ], [ third.id, target_topic.id, "in" ])
      end
    end

    context "with patch branches" do
      def patch_message(topic, at)
        create(:message, topic: topic, created_at: at, is_patch_submission: true)
      end

      it "moves branch rows to the target" do
        row = create(:patch_branch, topic: source_topic, message: patch_message(source_topic, 1.day.ago))

        service.call

        expect(row.reload.topic).to eq(target_topic)
      end

      it "lets the pushed newest patchset retire the other current rows" do
        old = create(:patch_branch, topic: source_topic, message: patch_message(source_topic, 3.days.ago), pushed_at: 3.days.ago)
        newest = create(:patch_branch, topic: target_topic, message: patch_message(target_topic, 1.hour.from_now), pushed_at: Time.current)

        service.call

        expect(old.reload.superseded_by).to eq(newest)
        expect(newest.reload.superseded_by).to be_nil
      end

      it "keeps both rows current while the newest patchset is unpushed" do
        old = create(:patch_branch, topic: source_topic, message: patch_message(source_topic, 3.days.ago), pushed_at: 3.days.ago)
        newest = create(:patch_branch, topic: target_topic, message: patch_message(target_topic, 1.hour.from_now), status: "failed")

        service.call

        expect([ old, newest ].map { |r| r.reload.superseded_by_id }).to eq([ nil, nil ])
      end
    end

    context "with lineage data" do
      it "moves runs, lineages, verdicts and pairs to the target" do
        run = create(:patchset_run, topic: source_topic)
        lineage = create(:patchset_lineage, patchset_run: run)
        verdict = create(:commit_verdict, patchset_run: run)
        pair = create(:patchset_pair, topic: source_topic)

        service.call

        expect([ run, lineage, verdict, pair ].map { |r| r.reload.topic_id }).to all(eq(target_topic.id))
        expect(PatchsetRun.current_for(target_topic.id)).to eq(run)
      end

      # their bundle saw one side only; a full run would drop the other side's llm links
      it "drops claimed runs of both topics" do
        done = create(:patchset_run, topic: source_topic)
        claimed = [ source_topic, target_topic ].map do |t|
          create(:patchset_run, topic: t, status: "claimed", claimed_at: Time.current, finished_at: nil)
        end

        service.call

        expect(PatchsetRun.where(id: claimed.map(&:id))).to be_empty
        expect(done.reload.topic_id).to eq(target_topic.id)
      end

      it "moves llm credits and rechecks, dropping an open recheck the target already has" do
        commit = create(:commit)
        other = create(:commit)
        llm = create(:commit_person, commit: commit, role: "author", source: "llm", topic: source_topic)
        parsed = create(:commit_person, commit: commit, role: "author", source: "parsed", topic: nil)
        dup = create(:lineage_recheck, topic: source_topic, commit: commit)
        kept = create(:lineage_recheck, topic: target_topic, commit: commit)
        moved = create(:lineage_recheck, topic: source_topic, commit: other)
        done = create(:lineage_recheck, topic: source_topic, commit: commit, done_at: 1.day.ago)

        service.call

        expect(llm.reload.topic_id).to eq(target_topic.id)
        expect(parsed.reload.topic_id).to be_nil
        expect(LineageRecheck.exists?(dup.id)).to be(false)
        expect([ kept, moved, done ].map { |r| r.reload.topic_id }).to all(eq(target_topic.id))
        expect(LineageRecheck.open.where(topic: target_topic).pluck(:commit_id)).to contain_exactly(commit.id, other.id)
      end
    end

    context "without a user" do
      it "merges when automatic" do
        result = described_class.new(source_topic: source_topic, target_topic: target_topic,
                                     merged_by: nil, automatic: true).call

        expect(result.success?).to be true
        expect(result.topic_merge.merged_by).to be_nil
      end

      it "refuses otherwise" do
        result = described_class.new(source_topic: source_topic, target_topic: target_topic, merged_by: nil).call

        expect(result.success?).to be false
      end
    end

    context "with topic stars" do
      let(:user1) { create(:user) }
      let(:user2) { create(:user) }

      before do
        create(:topic_star, user: user1, topic: source_topic)
        create(:topic_star, user: user2, topic: target_topic)
      end

      it "moves stars from source to target" do
        service.call

        expect(TopicStar.where(topic: source_topic).count).to eq(0)
        expect(TopicStar.where(topic: target_topic, user: user1).exists?).to be true
      end

      it "deduplicates stars when user starred both topics" do
        create(:topic_star, user: user1, topic: target_topic)

        service.call

        expect(TopicStar.where(topic: target_topic, user: user1).count).to eq(1)
      end
    end

    context "with notes" do
      before do
        author = create(:user)
        create(:note, topic: source_topic, author: author)
      end

      it "moves notes to target topic" do
        service.call

        expect(source_topic.notes.count).to eq(0)
        expect(target_topic.reload.notes.count).to be >= 1
      end
    end
  end

  describe "#preview" do
    subject(:service) do
      described_class.new(
        source_topic: source_topic,
        target_topic: target_topic,
        merged_by: admin_user
      )
    end

    it "returns source topic summary" do
      preview = service.preview

      expect(preview[:source][:id]).to eq(source_topic.id)
      expect(preview[:source][:title]).to eq(source_topic.title)
      expect(preview[:source][:message_count]).to eq(source_topic.message_count)
    end

    it "returns target topic summary" do
      preview = service.preview

      expect(preview[:target][:id]).to eq(target_topic.id)
      expect(preview[:target][:title]).to eq(target_topic.title)
    end

    it "returns merged result preview" do
      preview = service.preview

      expect(preview[:result][:total_message_count]).to eq(
        source_topic.message_count + target_topic.message_count
      )
    end
  end

  describe "bug states" do
    it "merges the bug state with the topics" do
      create(:bug_state, topic: source_topic, human: true, verdict: "needs_info", impact: nil, effect: nil)
      edit = create(:wiki_edit, topic: source_topic, user: admin_user, kind: "agree")
      result = described_class.new(source_topic: source_topic, target_topic: target_topic,
                                   merged_by: admin_user).call
      expect(result.success?).to be(true)
      expect(BugState.where(topic_id: source_topic.id)).to be_empty
      expect(BugState.find_by(topic_id: target_topic.id).verdict).to eq("needs_info")
      expect(edit.reload.topic_id).to eq(target_topic.id)
    end
  end
end
