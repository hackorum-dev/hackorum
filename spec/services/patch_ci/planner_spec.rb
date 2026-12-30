require "rails_helper"

RSpec.describe PatchCi::Planner do
  # a sha the repo state factory never generates, so a row carrying it is on
  # some base other than master
  NON_MASTER_SHA = "b" * 40

  let!(:repo_state) { create(:patch_ci_repo_state) }

  def planner
    described_class.new(repo_state: PatchCiRepoState.current)
  end

  def kinds_of(items) = items.map(&:kind)

  def patch_message(topic, created_at: 2.days.ago)
    create(:message, topic: topic, created_at: created_at, is_patch_submission: true)
  end

  def items_of(kind, limit: nil)
    planner.plan(limit: limit).select { |item| item.kind == kind }
  end

  # CommitCutoff and the merged-thread rule have their own specs; this pins
  # that every tier goes through them
  it "leaves merged threads and pre-commit patchsets out of every tier" do
    make = {
      new_version: ->(topic, at) { patch_message(topic, created_at: at) },
      backfill: ->(topic, at) { create(:patch_branch, topic: topic, message: patch_message(topic, created_at: at)) },
      rebase: lambda do |topic, at|
        create(:patch_branch, topic: topic, message: patch_message(topic, created_at: at), pushed_at: 1.day.ago,
                              base_sha: NON_MASTER_SHA, base_committed_at: 10.days.ago)
      end
    }
    kept = make.to_h do |kind, build|
      build.call(create(:topic, merged_into_topic_id: create(:topic).id), 2.days.ago)
      landed, followup = create_list(:topic, 2).each do |topic|
        create(:commit_topic, topic: topic, commit: create(:commit, committed_at: 3.days.ago))
      end
      build.call(landed, 5.days.ago)
      build.call(followup, 1.day.ago)
      [ kind, followup.id ]
    end

    expect(planner.plan.to_h { |item| [ item.kind, item.topic_id ] }).to eq(kept)
    expect(planner.counts).to eq(new_version: 1, backfill: 1, rebase: 1)
  end

  describe "tier 1 new_version" do
    it "emits the latest patch message that has no branch row" do
      topic = create(:topic)
      msg = patch_message(topic)

      items = items_of(:new_version)

      expect(items.map(&:message)).to eq([ msg ])
      expect(items.first.patch_branch).to be_nil
    end

    it "does not emit when a row exists for that exact message, even a failed one" do
      topic = create(:topic)
      msg = patch_message(topic)
      create(:patch_branch, topic: topic, message: msg, status: "failed", failure_stage: "extract")

      expect(items_of(:new_version)).to be_empty
    end

    it "does not emit messages older than WORK_FROM" do
      topic = create(:topic)
      patch_message(topic, created_at: PatchCi::Config::WORK_FROM - 1.year)

      expect(items_of(:new_version)).to be_empty
    end

    it "emits the topic when only an older message has a row" do
      topic = create(:topic)
      old_msg = patch_message(topic, created_at: 10.days.ago)
      new_msg = patch_message(topic, created_at: 1.day.ago)
      create(:patch_branch, topic: topic, message: old_msg,
                            status: "failed", failure_stage: "extract")

      expect(items_of(:new_version).map(&:message)).to eq([ new_msg ])
    end

    it "orders newest message first" do
      older = patch_message(create(:topic), created_at: 5.days.ago)
      newer = patch_message(create(:topic), created_at: 1.day.ago)

      expect(items_of(:new_version).map(&:message)).to eq([ newer, older ])
    end

    it "schedules unattempted messages before interrupted retries (ordered by attempted_at asc) and stops at 2 interruptions" do
      unattempted = patch_message(create(:topic), created_at: 5.days.ago)

      retry_older_topic = create(:topic)
      retry_older_msg = patch_message(retry_older_topic, created_at: 1.day.ago)
      create(:patch_branch, topic: retry_older_topic, message: retry_older_msg, status: "failed",
                            failure_stage: "error", interrupted_attempts: 1, attempted_at: 2.hours.ago)

      retry_newer_topic = create(:topic)
      retry_newer_msg = patch_message(retry_newer_topic, created_at: 1.hour.ago)
      create(:patch_branch, topic: retry_newer_topic, message: retry_newer_msg, status: "failed",
                            failure_stage: "error", interrupted_attempts: 1, attempted_at: 1.hour.ago)

      exhausted_topic = create(:topic)
      exhausted_msg = patch_message(exhausted_topic, created_at: 30.minutes.ago)
      create(:patch_branch, topic: exhausted_topic, message: exhausted_msg, status: "failed",
                            failure_stage: "error", interrupted_attempts: 2, attempted_at: 3.hours.ago)

      expect(items_of(:new_version).map(&:message)).to eq([ unattempted, retry_older_msg, retry_newer_msg ])
    end
  end

  describe "tier 2 backfill" do
    it "emits applied rows never pushed with no ci_status" do
      topic = create(:topic)
      row = create(:patch_branch, topic: topic, status: "applied", pushed_at: nil, ci_status: nil)

      items = items_of(:backfill)

      expect(items.map(&:patch_branch)).to eq([ row ])
      expect(items.first.message).to eq(row.message)
    end

    it "emits push_failed rows once the retry backoff expired" do
      row = create(:patch_branch, status: "applied", pushed_at: nil, ci_status: "push_failed",
                                  updated_at: (PatchCi::Config::PUSH_RETRY_MINUTES + 1).minutes.ago)

      expect(items_of(:backfill).map(&:patch_branch)).to eq([ row ])
    end

    it "holds back a push_failed row still inside the backoff" do
      create(:patch_branch, status: "applied", pushed_at: nil, ci_status: "push_failed",
                            updated_at: 1.minute.ago)

      expect(items_of(:backfill)).to be_empty
    end

    it "emits one row per topic" do
      topic = create(:topic)
      older = create(:patch_branch, topic: topic, status: "applied", pushed_at: nil,
                                    message: create(:message, topic: topic, created_at: 9.days.ago))
      create(:patch_branch, topic: topic, status: "applied", pushed_at: nil,
                            message: create(:message, topic: topic, created_at: 2.days.ago))

      items = items_of(:backfill)

      expect(items.size).to eq(1)
      expect(items.first.patch_branch).not_to eq(older)
    end

    it "does not emit ci_none rows" do
      create(:patch_branch, status: "applied", pushed_at: nil, ci_status: "ci_none")

      expect(items_of(:backfill)).to be_empty
    end

    describe "rows skipped by the old .github rule" do
      let(:topic) { create(:topic) }
      let(:sent) { Time.utc(2026, 11, 1, 12) }

      def skipped(sent_at: sent, **attrs)
        create(:patch_branch, topic: topic, message: create(:message, topic: topic, created_at: sent_at),
                              ci_status: "ci_none", ci_skip_reason: PatchCi::PushGuard::OLD_GITHUB_REASON, **attrs)
      end

      def backfilled = items_of(:backfill).map(&:patch_branch)

      it "emits them, the new reason not" do
        skipped(sent_at: sent + 1.hour, ci_skip_reason: PatchCi::PushGuard::GITHUB_REASON)
        row = skipped

        expect(backfilled).to eq([ row ])
      end

      it "leaves out superseded, lineage only and merged ones" do
        skipped(superseded_by: create(:patch_branch, pushed_at: 1.day.ago))
        skipped(lineage_only: true)
        expect(backfilled).to be_empty

        skipped
        topic.update!(merged_into_topic: create(:topic))
        expect(backfilled).to be_empty
      end

      it "leaves them out once something was committed at their time or later" do
        row = skipped
        topic.update!(last_commit_at: sent)
        expect(backfilled).to be_empty

        topic.update!(last_commit_at: sent - 1.second)
        expect(backfilled).to eq([ row ])
      end

      it "waits for a newer row that rests after a failed push, not for an older one" do
        row = skipped
        resting = { topic: topic, ci_status: "push_failed", updated_at: 1.minute.ago }
        create(:patch_branch, message: create(:message, topic: topic, created_at: sent - 1.day), **resting)
        expect(backfilled).to eq([ row ])

        newer = create(:patch_branch, message: create(:message, topic: topic, created_at: sent + 1.day), **resting)
        expect(backfilled).to be_empty

        newer.update_columns(updated_at: (PatchCi::Config::PUSH_RETRY_MINUTES + 1).minutes.ago)
        expect(backfilled).to eq([ newer ])
      end
    end

    it "does not emit superseded rows" do
      newer = create(:patch_branch)
      create(:patch_branch, status: "applied", pushed_at: nil, superseded_by_id: newer.id)

      expect(items_of(:backfill).map(&:patch_branch)).to eq([ newer ])
    end

    it "orders newest message first" do
      old_row = create(:patch_branch, status: "applied", pushed_at: nil,
                                     message: create(:message, created_at: 9.days.ago))
      new_row = create(:patch_branch, status: "applied", pushed_at: nil,
                                      message: create(:message, created_at: 2.days.ago))

      expect(items_of(:backfill).map(&:patch_branch)).to eq([ new_row, old_row ])
    end
  end

  describe "tier 3 rebase" do
    def pushed_row(topic, **attrs)
      create(:patch_branch, { topic: topic, status: "applied", pushed_at: 1.day.ago,
                              base_sha: NON_MASTER_SHA, base_committed_at: 10.days.ago }.merge(attrs))
    end

    it "emits rows on a non-master base, stalest first" do
      fresher = pushed_row(create(:topic), base_committed_at: 5.days.ago)
      stalest = pushed_row(create(:topic), base_committed_at: 20.days.ago)

      expect(items_of(:rebase).map(&:patch_branch)).to eq([ stalest, fresher ])
    end

    it "orders equally aged nil base_committed_at rows by id" do
      attempted_at = 3.days.ago
      first = pushed_row(create(:topic), base_committed_at: nil, last_master_apply_at: attempted_at)
      second = pushed_row(create(:topic), base_committed_at: nil, last_master_apply_at: attempted_at)

      expect(items_of(:rebase).map(&:patch_branch)).to eq([ first, second ])
    end

    it "puts the least recently attempted row first, even if its base is fresher" do
      # both probes clear the throttle, so the pair pins the sort direction
      recently_tried = pushed_row(create(:topic), base_committed_at: 20.days.ago,
                                                  last_master_apply_at: 2.days.ago)
      long_untried = pushed_row(create(:topic), base_committed_at: 5.days.ago,
                                                last_master_apply_at: 5.days.ago)

      expect(items_of(:rebase).map(&:patch_branch)).to eq([ long_untried, recently_tried ])
    end

    it "puts never attempted rows ahead of attempted ones" do
      attempted = pushed_row(create(:topic), base_committed_at: 20.days.ago,
                                             last_master_apply_at: 5.days.ago)
      never = pushed_row(create(:topic), base_committed_at: 5.days.ago, last_master_apply_at: nil)

      expect(items_of(:rebase).map(&:patch_branch)).to eq([ never, attempted ])
    end

    # a conflict is already implied by a base that is not master, so the error
    # column must not become a filter again the way it was before
    it "treats a conflicting row like any other, master_apply_error is not a filter" do
      row = pushed_row(create(:topic), base_committed_at: 1.day.ago,
                                       master_apply_error: "conflict in src/backend")

      expect(items_of(:rebase).map(&:patch_branch)).to eq([ row ])
    end

    it "does not emit rows with ci in flight" do
      pushed_row(create(:topic), ci_status: "running")

      expect(items_of(:rebase)).to be_empty
    end

    it "emits rows whose ci already reached a verdict, infra_error included" do
      done = pushed_row(create(:topic), ci_status: "success", base_committed_at: 20.days.ago)
      infra = pushed_row(create(:topic), ci_status: "infra_error", base_committed_at: 10.days.ago)

      expect(items_of(:rebase).map(&:patch_branch)).to eq([ done, infra ])
    end

    it "does not emit a row already sitting on the current master" do
      pushed_row(create(:topic), base_sha: repo_state.master_sha, base_committed_at: 1.day.ago)

      expect(items_of(:rebase)).to be_empty
    end

    # never-pushed rows belong to backfill. plan hides the overlap behind the
    # per-topic dedupe, so assert on counts: that is where a rebase forecast
    # inflated by the whole backfill queue would show up
    it "does not count a never pushed row, however far its base is from master" do
      pushed_row(create(:topic), pushed_at: nil, base_committed_at: 1.day.ago)

      expect(planner.counts[:rebase]).to eq(0)
      expect(planner.counts[:backfill]).to eq(1)
    end

    it "does not emit a row whose base has aged past the retirement window" do
      pushed_row(create(:topic),
                 base_committed_at: repo_state.master_committed_at -
                                    (PatchCi::Config::REBASE_AFTER_DAYS + 1).days)

      expect(items_of(:rebase)).to be_empty
    end

    # MasterCheck#due owns the clause and its own spec; this pins that the tier uses it
    it "leaves out a row probed inside the throttle window" do
      pushed_row(create(:topic), last_master_apply_at: 1.hour.ago)
      due = pushed_row(create(:topic), last_master_apply_at: (PatchCi::Config::MASTER_CHECK_AFTER_HOURS + 1).hours.ago)

      expect(items_of(:rebase).map(&:patch_branch)).to eq([ due ])
    end

    it "emits rows on threads with no recent message - staleness is the base, not the discussion" do
      quiet_topic = create(:topic)
      row = pushed_row(quiet_topic)
      # creating the row's message bumps last_message_at, so age the thread after
      quiet_topic.update_column(:last_message_at, 90.days.ago)

      expect(items_of(:rebase).map(&:patch_branch)).to eq([ row ])
    end

    it "emits failed never-pushed rows whose failure_stage is apply" do
      row = create(:patch_branch, topic: create(:topic), status: "failed",
                                  failure_stage: "apply", pushed_at: nil,
                                  base_committed_at: 5.days.ago)

      expect(items_of(:rebase).map(&:patch_branch)).to eq([ row ])
    end

    it "does not emit a failed apply row whose base has aged past the retirement window" do
      create(:patch_branch, topic: create(:topic), status: "failed",
                            failure_stage: "apply", pushed_at: nil,
                            base_committed_at: repo_state.master_committed_at -
                                               (PatchCi::Config::REBASE_AFTER_DAYS + 1).days)

      expect(items_of(:rebase)).to be_empty
    end

    it "emits a base_detection failure whose submission is inside the window" do
      row = create(:patch_branch, topic: create(:topic), status: "failed",
                                  failure_stage: "base_detection", pushed_at: nil,
                                  base_sha: nil, base_committed_at: nil,
                                  message: create(:message, created_at: 5.days.ago))

      expect(items_of(:rebase).map(&:patch_branch)).to eq([ row ])
    end

    it "does not emit a base_detection failure whose submission has aged out" do
      create(:patch_branch, topic: create(:topic), status: "failed",
                            failure_stage: "base_detection", pushed_at: nil,
                            base_sha: nil, base_committed_at: nil,
                            message: create(:message,
                                            created_at: (PatchCi::Config::REBASE_AFTER_DAYS + 1).days.ago))

      expect(items_of(:rebase)).to be_empty
    end

    it "does not emit failed rows whose failure_stage is extract" do
      create(:patch_branch, topic: create(:topic), status: "failed",
                            failure_stage: "extract", pushed_at: nil)

      expect(items_of(:rebase)).to be_empty
    end

    it "excludes rows with interrupted_attempts >= 2" do
      once = pushed_row(create(:topic), interrupted_attempts: 1)
      pushed_row(create(:topic), interrupted_attempts: 2)

      expect(items_of(:rebase).map(&:patch_branch)).to eq([ once ])
    end
  end

  describe "priority and limits" do
    def one_of_each
      new_version_topic = create(:topic)
      patch_message(new_version_topic)
      create(:patch_branch, status: "applied", pushed_at: nil, ci_status: nil,
                            base_sha: NON_MASTER_SHA, base_committed_at: 10.days.ago)
      create(:patch_branch, topic: create(:topic), status: "applied", pushed_at: 1.day.ago,
                            base_sha: NON_MASTER_SHA, base_committed_at: 10.days.ago)
    end

    it "orders tiers new_version, backfill, rebase and counts every tier" do
      one_of_each

      expect(kinds_of(planner.plan)).to eq([ :new_version, :backfill, :rebase ])
      expect(planner.counts).to eq(new_version: 1, backfill: 1, rebase: 1)
    end

    describe "per-topic dedupe" do
      # topic with a stale pushed row AND a newer rowless patch message
      def topic_in_two_tiers
        topic = create(:topic)
        create(:patch_branch, topic: topic, status: "applied", pushed_at: 1.day.ago,
                              base_sha: NON_MASTER_SHA, base_committed_at: 10.days.ago)
        patch_message(topic, created_at: 1.day.ago)
        topic
      end

      it "keeps only the highest tier for a topic" do
        topic = topic_in_two_tiers

        items = planner.plan

        expect(kinds_of(items)).to eq([ :new_version ])
        expect(items.first.message.topic_id).to eq(topic.id)
      end

      it "still spends the limit on other topics, not on the dropped row" do
        topic_in_two_tiers
        other = create(:topic)
        rebase_row = create(:patch_branch, topic: other, status: "applied", pushed_at: 1.day.ago,
                                           base_sha: NON_MASTER_SHA, base_committed_at: 20.days.ago)

        items = planner.plan(limit: 2)

        expect(kinds_of(items)).to eq([ :new_version, :rebase ])
        expect(items.last.patch_branch).to eq(rebase_row)
      end

      it "leaves counts as raw per-tier totals that may overlap topics" do
        topic_in_two_tiers

        expect(planner.counts).to eq(new_version: 1, backfill: 0, rebase: 1)
      end
    end

    it "fills the limit from the top tier only" do
      3.times { |i| patch_message(create(:topic), created_at: (i + 1).days.ago) }
      one_of_each

      items = planner.plan(limit: 2)

      expect(kinds_of(items)).to eq([ :new_version, :new_version ])
      expect(planner.counts[:new_version]).to eq(4)
    end

    it "does not build lower tiers once the limit is full" do
      3.times { |i| patch_message(create(:topic), created_at: (i + 1).days.ago) }
      one_of_each
      subject_planner = planner

      expect(PatchBranch).not_to receive(:current)

      expect(subject_planner.plan(limit: 2).size).to eq(2)
    end

    it "spills into lower tiers when the top tier is short" do
      one_of_each

      expect(kinds_of(planner.plan(limit: 2))).to eq([ :new_version, :backfill ])
    end

    it "preloads the topic of every item message" do
      one_of_each

      planner.plan.each do |item|
        expect(item.message.association(:topic)).to be_loaded
        expect(item.message.topic).to be_present
      end
    end
  end

  describe "without a repo state" do
    subject(:no_state) { described_class.new(repo_state: nil) }

    it "plans nothing" do
      patch_message(create(:topic))

      expect(no_state.plan).to eq([])
      expect(no_state.counts).to eq(new_version: 0, backfill: 0, rebase: 0)
    end
  end
end
