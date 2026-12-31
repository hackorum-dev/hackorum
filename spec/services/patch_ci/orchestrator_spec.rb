require "rails_helper"

RSpec.describe PatchCi::Orchestrator do
  let(:master_sha) { "a" * 40 }
  let(:client) { instance_double(PatchCi::GithubClient, runs: [], in_flight_count: 0) }
  let(:pusher) { instance_double(PatchCi::Pusher) }
  let(:guard) { instance_double(PatchCi::PushGuard, check: nil) }
  let(:apply_one) { instance_double(PatchBranches::ApplyOne) }
  let(:fetch_result) do
    PatchCi::ResultRefs::FetchResult.new(ok: true, skipped_ids: Set.new, absent_ids: Set.new,
                                         terminal_errors: {}, selected_refs: {})
  end
  let(:refs) { instance_double(PatchCi::ResultRefs, fetch_for!: fetch_result, payloads: {}) }
  let(:pruner) { instance_double(PatchCi::ResultRefPruner, prune!: 0) }
  let(:planner) { instance_double(PatchCi::Planner, plan: []) }
  let(:repo) do
    instance_double(PatchBranches::GitRepo, commit_time: Time.current, commit_height: 100_000)
  end
  let(:master_sync) do
    instance_double(PatchCi::MasterSync,
                    call: PatchCi::MasterSync::Result.new(sha: master_sha, fetch_failed: false,
                                                          mirror_error: nil))
  end

  before do
    allow(PatchCi::DashboardBroadcast).to receive(:refresh!)
  end

  def orchestrator(**opts)
    described_class.new(client: client, pusher: pusher, guard: guard, apply_one: apply_one,
                        result_refs: refs, pruner: pruner, repo: repo, master_sync: master_sync,
                        planner_factory: ->(_state) { planner }, **opts)
  end

  def backfill_item(row)
    PatchCi::Planner::WorkItem.new(kind: :backfill, patch_branch: row, message: row.message)
  end

  def github_run(id)
    PatchCi::GithubClient::Run.new(id: id, attempt: 1, branch: "t1_1", status: "completed",
                                   conclusion: "success", head_sha: "a" * 40)
  end

  def plans(*items)
    allow(planner).to receive(:plan).and_return(items)
  end

  it "refreshes the repo state from the sha master sync resolved" do
    orchestrator.cycle

    state = PatchCiRepoState.current
    expect(master_sync).to have_received(:call)
    expect(state.master_sha).to eq(master_sha)
    expect(state.master_commit_height).to eq(100_000)
  end

  it "does not re-read runs whose verdict the branch already took" do
    branch = create(:patch_branch, branch_name: "t1_1", pushed_head_sha: "a" * 40)
    run = create(:patch_ci_run, patch_branch: branch, github_run_id: 7, run_attempt: 1,
                                status: "success", head_sha: "a" * 40, payload: { "schema" => 1 })
    branch.update!(latest_ci_run_id: run.id)
    allow(client).to receive(:runs).and_return([ github_run(7), github_run(8) ])
    expect(refs).to receive(:fetch_for!).with([ github_run(8) ]).and_return(
      PatchCi::ResultRefs::FetchResult.new(
        ok: true, skipped_ids: Set.new, absent_ids: Set.new, terminal_errors: {},
        selected_refs: { 8 => "refs/hackorum-ci/t1_1/8" }
      )
    )
    expect(refs).to receive(:payloads).with(only: { 8 => "refs/hackorum-ci/t1_1/8" }).and_return({})

    orchestrator.cycle
  end

  it "pushes up to the free slots" do
    rows = Array.new(3) { create(:patch_branch) }
    plans(*rows.map { |row| backfill_item(row) })
    expect(pusher).to receive(:push).exactly(3).times.and_return(true)

    result = orchestrator(budget: 5).cycle

    expect(result[:pushed]).to eq(3)
    expect(result[:free_slots]).to eq(5)
  end

  it "stops executing once the free slots are filled" do
    rows = Array.new(3) { create(:patch_branch) }
    plans(*rows.map { |row| backfill_item(row) })
    expect(pusher).to receive(:push).once.and_return(true)

    expect(orchestrator(budget: 1).cycle[:pushed]).to eq(1)
  end

  it "pushes nothing and never reports negative free slots when the budget is full" do
    allow(client).to receive(:in_flight_count).and_return(PatchCi::Config::BUDGET + 7)
    expect(planner).not_to receive(:plan)
    expect(pusher).not_to receive(:push)

    expect(orchestrator.cycle[:free_slots]).to eq(0)
  end

  it "counts pushes github has not turned into runs yet against the budget, planning 3x the free slots" do
    create_list(:patch_branch, 3, ci_status: "pushed_awaiting_ci", pushed_at: 5.minutes.ago)
    create(:patch_branch, ci_status: "pushed_awaiting_ci", pushed_at: 1.day.ago)
    expect(planner).to receive(:plan).with(limit: 6).and_return([])

    result = orchestrator(budget: 5).cycle

    expect(result).to include(in_flight: 3, unseen: 3, free_slots: 2)
  end

  it "pushes nothing when the API call fails" do
    allow(client).to receive(:runs).and_raise(PatchCi::GithubClient::Error, "403")
    expect(pusher).not_to receive(:push)
    expect(planner).not_to receive(:plan)

    result = orchestrator.cycle

    expect(result).to include(pushed: 0, in_flight: nil, free_slots: 0, refs_stale: true)
    expect(result[:error]).to include("403")
  end

  it "pushes nothing when in_flight_count fails" do
    allow(client).to receive(:in_flight_count).and_raise(PatchCi::GithubClient::Error, "rate limited")
    expect(pusher).not_to receive(:push)
    expect(planner).not_to receive(:plan)

    result = orchestrator.cycle

    expect(result[:pushed]).to eq(0)
    expect(result[:error]).to include("rate limited")
  end

  it "skips ingestion, marking and pruning when the ref fetch fails" do
    allow(refs).to receive(:fetch_for!)
      .and_return(PatchCi::ResultRefs::FetchResult.new(ok: false, skipped_ids: Set.new,
                                                       terminal_errors: {}, error: "ref fetch failed"))
    expect(refs).not_to receive(:payloads)
    expect(PatchCi::StuckRunMarker).not_to receive(:new)
    expect(pruner).not_to receive(:prune!)

    result = nil
    expect { result = orchestrator.cycle }.to output(/result refs stale \(ref fetch failed\)/).to_stderr

    expect(result[:refs_stale]).to eq(true)
    expect(result[:ingested]).to eq({})
    expect(result[:pruned]).to eq(0)
    expect(result[:error]).to be_nil
  end

  it "skips ingestion, marking and pruning when the payload read signals trouble" do
    row = create(:patch_branch)
    plans(backfill_item(row))
    allow(client).to receive(:runs).and_return([ github_run(9) ])
    allow(refs).to receive(:fetch_for!).and_return(
      PatchCi::ResultRefs::FetchResult.new(
        ok: true, skipped_ids: Set.new, absent_ids: Set.new, terminal_errors: {},
        selected_refs: { 9 => "refs/hackorum-ci/t1_1/9" }
      )
    )
    allow(refs).to receive(:payloads).and_raise(PatchCi::ResultRefs::ReadError, "truncated")
    expect(PatchCi::StuckRunMarker).not_to receive(:new)
    expect(pruner).not_to receive(:prune!)
    expect(pusher).to receive(:push).and_return(true)

    result = nil
    expect { result = orchestrator.cycle }.to output(/result refs stale \(truncated\)/).to_stderr

    expect(result[:refs_stale]).to eq(true)
    expect(result[:ingested]).to eq({})
    expect(result[:pushed]).to eq(1)
  end

  it "marks stuck runs and prunes refs on a healthy cycle" do
    marker = instance_double(PatchCi::StuckRunMarker, call: 0)
    allow(PatchCi::StuckRunMarker).to receive(:new).and_return(marker)
    allow(pruner).to receive(:prune!).and_return(4)

    expect(marker).to receive(:call)
    expect(orchestrator.cycle[:pruned]).to eq(4)
  end

  # master sync and the era skip reset run ahead of anything that can raise
  # GithubClient::Error: an era image landing has to unstrand its rows, and a
  # lost cycle still has to say why the fork's master is not moving
  it "clears era skips and reports the mirror even when the github fetch fails" do
    reset = instance_double(PatchCi::EraSkipReset, call: 3)
    allow(PatchCi::EraSkipReset).to receive(:new).and_return(reset)
    allow(master_sync).to receive(:call).and_return(
      PatchCi::MasterSync::Result.new(sha: master_sha, fetch_failed: false, mirror_error: "Write access denied"))
    allow(client).to receive(:runs).and_raise(PatchCi::GithubClient::Error, "boom")

    expect(orchestrator.cycle).to include(error: "boom", era_skips_cleared: 3, mirror_error: "Write access denied")
  end

  describe "rows skipped by the old .github rule" do
    let(:topic) { create(:topic) }
    let(:old_skip) { { ci_status: "ci_none", ci_skip_reason: PatchCi::PushGuard::OLD_GITHUB_REASON } }

    def skipped(age, **attrs)
      message = create(:message, topic: topic, created_at: age.ago, is_patch_submission: true)
      create(:patch_branch, topic: topic, message: message, **old_skip, **attrs)
    end

    def cycle(**opts) = orchestrator(planner_factory: ->(state) { PatchCi::Planner.new(repo_state: state) }, **opts).cycle

    before do
      allow(pusher).to receive(:push) do |row|
        row.update!(pushed_at: Time.current, ci_status: "pushed_awaiting_ci", ci_skip_reason: nil)
      end
      allow(pusher).to receive(:skip) { |row, reason| row.update!(ci_status: "ci_none", ci_skip_reason: reason) }
    end

    it "pushes the newest one, the older ones retire with their reason" do
      newest = skipped(1.day)
      older = skipped(2.days)
      superseded = skipped(3.days, superseded_by: newest)

      expect([ cycle[:pushed], cycle[:pushed] ]).to eq([ 1, 0 ])

      expect(newest.reload.ci_status).to eq("pushed_awaiting_ci")
      expect(older.reload).to have_attributes(superseded_by_id: newest.id, pushed_at: nil, **old_skip)
      expect(superseded.reload).to have_attributes(pushed_at: nil, **old_skip)
    end

    it "checks each row once, newest first" do
      older = skipped(2.days)
      newest = skipped(1.day)
      checked = []
      allow(guard).to receive(:check) { |row| checked << row.id; PatchCi::PushGuard::GITHUB_REASON }

      3.times { cycle }

      expect(checked).to eq([ newest.id, older.id ])
      expect([ newest, older ].map { |row| row.reload.ci_skip_reason }.uniq).to eq([ PatchCi::PushGuard::GITHUB_REASON ])
    end

    it "keeps the reason when a newer submission without a row wins the topic" do
      old = skipped(2.days)
      message = create(:message, topic: topic, is_patch_submission: true, created_at: 1.day.ago)
      allow(apply_one).to receive(:call).with(message.id, master_sha: master_sha) do
        [ :applied_on_master, create(:patch_branch, topic: topic, message: message) ]
      end

      expect(cycle[:pushed]).to eq(1)

      expect(old.reload).to have_attributes(**old_skip)
      expect(old.superseded_by_id).to be_present
    end

    it "keeps the reason while there is no slot, github is down or it is a dry run" do
      row = skipped(1.day)
      create(:patch_ci_repo_state)

      cycle(budget: 0)
      expect { cycle(dry_run: true) }.to output(/backfill #{row.branch_name}/).to_stdout
      allow(client).to receive(:runs).and_raise(PatchCi::GithubClient::Error, "boom")
      cycle

      expect(row.reload).to have_attributes(**old_skip)
    end
  end

  describe "new_version items" do
    let(:topic) { create(:topic) }
    let(:message) { create(:message, topic: topic, is_patch_submission: true) }
    let!(:old_row) { create(:patch_branch, topic: topic, pushed_at: 1.day.ago) }
    let(:new_row) { create(:patch_branch, topic: topic, message: message) }

    before do
      plans(PatchCi::Planner::WorkItem.new(kind: :new_version, message: message))
    end

    it "applies, pushes and supersedes the older rows" do
      allow(apply_one).to receive(:call).with(message.id, master_sha: master_sha)
                                       .and_return([ :applied_on_master, new_row ])
      expect(pusher).to receive(:push).with(new_row) { |row| row.update!(pushed_at: Time.current) }

      expect(orchestrator.cycle[:pushed]).to eq(1)
      expect(old_row.reload.superseded_by_id).to eq(new_row.id)
    end

    it "does not supersede when the push fails" do
      allow(apply_one).to receive(:call).and_return([ :applied_on_master, new_row ])
      allow(pusher).to receive(:push).and_return(false)

      expect(orchestrator.cycle[:pushed]).to eq(0)
      expect(old_row.reload.superseded_by_id).to be_nil
    end

    it "pushes nothing when the apply did not produce an applied row" do
      failed = create(:patch_branch, topic: topic, message: message, status: "failed")
      allow(apply_one).to receive(:call).and_return([ :apply_failed, failed ])
      expect(pusher).not_to receive(:push)

      expect(orchestrator.cycle[:pushed]).to eq(0)
      expect(old_row.reload.superseded_by_id).to be_nil
    end

    it "pushes nothing when the apply returned no row" do
      allow(apply_one).to receive(:call).and_return([ :extract_failed, nil ])
      expect(pusher).not_to receive(:push)

      expect(orchestrator.cycle[:pushed]).to eq(0)
    end

    it "records the guard's refusal on the fresh row instead of pushing" do
      allow(apply_one).to receive(:call).and_return([ :applied_on_master, new_row ])
      allow(guard).to receive(:check).and_return("patchset touches .github/")
      expect(pusher).to receive(:skip).with(new_row, "patchset touches .github/")
      expect(pusher).not_to receive(:push)

      expect(orchestrator.cycle[:pushed]).to eq(0)
      expect(old_row.reload.superseded_by_id).to be_nil
    end
  end

  describe "rebase items" do
    let(:row) { create(:patch_branch, pushed_at: 1.day.ago) }

    before do
      plans(PatchCi::Planner::WorkItem.new(kind: :rebase, patch_branch: row, message: row.message))
    end

    it "pushes the refreshed row when the master probe applies" do
      allow(apply_one).to receive(:call)
        .with(row.message_id, master_sha: master_sha, master_only: true)
        .and_return([ :applied_on_master, row ])
      # written behind the in-memory row's back: only a reload sees it
      PatchBranch.where(id: row.id).update_all(base_sha: master_sha)
      expect(pusher).to receive(:push).with(having_attributes(base_sha: master_sha)).and_return(true)

      expect(orchestrator.cycle[:pushed]).to eq(1)
    end

    # an infra failure writes nothing to the row, so the cycle line is the only
    # place it can show up - and a worktree that has stopped applying anything
    # must not look like a quiet cycle
    it "counts an infra failure as a failed item and names it" do
      allow(apply_one).to receive(:call).and_return([ :infra_failed, row ])
      expect(pusher).not_to receive(:push)

      result = nil
      expect { result = orchestrator.cycle }.to output(/infra failure/).to_stderr

      expect(result).to include(pushed: 0, failed: 1)
    end

    it "pushes nothing when the master probe fails" do
      allow(apply_one).to receive(:call).and_return([ :master_apply_failed, row ])
      expect(pusher).not_to receive(:push)

      expect(orchestrator.cycle[:pushed]).to eq(0)
    end
  end

  describe "superseding" do
    let(:topic) { create(:topic) }
    let(:old_message) { create(:message, topic: topic, is_patch_submission: true, created_at: 3.days.ago) }
    let(:new_message) { create(:message, topic: topic, is_patch_submission: true, created_at: 1.day.ago) }
    let(:old_row) { create(:patch_branch, topic: topic, message: old_message, pushed_at: 2.days.ago) }
    let(:new_row) { create(:patch_branch, topic: topic, message: new_message) }

    it "does not push a second row of the same topic behind the first" do
      # the guard only sees the supersede the first push wrote if the row is
      # re-read: the planned copy still says superseded_by_id nil
      plans(backfill_item(new_row), backfill_item(old_row))
      allow(guard).to receive(:check) { |row| row.superseded_by_id ? "row superseded" : nil }
      expect(pusher).to receive(:push).with(new_row) { |row| row.update!(pushed_at: Time.current) }
      expect(pusher).to receive(:skip).with(old_row, "row superseded")

      expect(orchestrator.cycle[:pushed]).to eq(1)
    end
  end

  it "caps total pushes across cycles with max_pushes" do
    rows = Array.new(2) { create(:patch_branch) }
    plans(*rows.map { |row| backfill_item(row) })
    allow(pusher).to receive(:push).and_return(true)

    runner = orchestrator(max_pushes: 1)

    expect(runner.cycle[:pushed]).to eq(1)
    second = runner.cycle
    expect(second[:pushed]).to eq(0)
    expect(second[:free_slots]).to eq(0)
    expect(pusher).to have_received(:push).once
  end

  it "survives an item that blows up, counts it and continues with the next" do
    bad, good = create(:patch_branch), create(:patch_branch)
    plans(backfill_item(bad), backfill_item(good))
    allow(guard).to receive(:check).with(bad).and_raise("git exploded")
    allow(guard).to receive(:check).with(good).and_return(nil)
    expect(pusher).to receive(:push).with(good).and_return(true)

    result = nil
    expect { result = orchestrator.cycle }.to output(/1 item\(s\) failed this cycle.*git exploded/).to_stderr

    expect(result).to include(pushed: 1, failed: 1)
  end

  it "records an apply exception on the row and keeps going" do
    row = create(:patch_branch, pushed_at: 1.day.ago)
    plans(PatchCi::Planner::WorkItem.new(kind: :rebase, patch_branch: row, message: row.message))
    allow(apply_one).to receive(:call).and_raise("worktree gone")
    expect(apply_one).to receive(:persist_error).with(an_instance_of(RuntimeError)).and_return(nil)
    expect(pusher).not_to receive(:push)

    result = nil
    expect { result = orchestrator.cycle }.to output(/worktree gone/).to_stderr

    expect(result).to include(pushed: 0, failed: 1)
  end

  describe "dry run" do
    let!(:state) { create(:patch_ci_repo_state) }

    it "ingests but executes, prunes, marks and broadcasts nothing" do
      row = create(:patch_branch)
      plans(backfill_item(row))
      expect(refs).not_to receive(:payloads)
      expect(apply_one).not_to receive(:call)
      expect(pusher).not_to receive(:push)
      expect(pusher).not_to receive(:skip)
      expect(pruner).not_to receive(:prune!)
      expect(PatchCi::StuckRunMarker).not_to receive(:new)
      expect(PatchCi::EraSkipReset).not_to receive(:new)
      expect(PatchCi::DashboardBroadcast).not_to receive(:refresh!)

      result = nil
      expect { result = orchestrator(dry_run: true).cycle }
        .to output(/\[dry-run\] backfill #{row.branch_name}/).to_stdout

      expect(result[:pushed]).to eq(0)
      expect(result[:refs_stale]).to eq(false)
    end

    it "does not fetch when a repo state row already exists" do
      orchestrator(dry_run: true).cycle

      expect(master_sync).not_to have_received(:call)
    end
  end

  describe "slug sync" do
    let(:slug_sync) { instance_double(PatchCi::SlugSync) }

    it "survives an exception" do
      allow(slug_sync).to receive(:call).and_raise(ActiveRecord::ConnectionNotEstablished, "db gone")

      result = orchestrator(slug_sync: slug_sync).cycle

      expect(result[:failed]).to eq(1)
      expect(result[:error]).to be_nil
      expect(result[:slugs_synced]).to be(false)
    end
  end

  context "with GitHub responses", :webmock do
    let(:client) { PatchCi::GithubClient.new(repo: "hackorum-dev/postgres", token: "tok") }
    let(:url) { "https://api.github.com/repos/hackorum-dev/postgres/actions/runs" }

    def api_run(id, **attrs)
      { id: id, event: "push", head_repository: { full_name: "hackorum-dev/postgres" },
        head_branch: "t1_1", status: "queued", head_sha: "a" * 40,
        created_at: Time.current.iso8601 }.merge(attrs)
    end

    before do
      stub_request(:get, url).with(query: hash_including({}))
        .to_return(status: 200, body: { total_count: 0, workflow_runs: [] }.to_json)
    end

    it "uses only eligible runs for ingestion and the push budget" do
      branch = create(:patch_branch, branch_name: "t1_1", pushed_head_sha: "a" * 40)
      rows = [ api_run(1), api_run(2, head_repository: { full_name: "fork/postgres" }),
               api_run(3, event: "pull_request"), api_run(4, head_repository: nil),
               api_run(5, head_branch: "hackorum-slugs") ]
      [ nil, "queued" ].each do |status|
        query = { "page" => "1", "per_page" => "100" }
        query["status"] = status if status
        stub_request(:get, url).with(query: query)
          .to_return(status: 200, body: { total_count: rows.size, workflow_runs: rows }.to_json)
      end
      # run 1 is queued (in-flight), so targeted fetching does not read its result ref
      expect(refs).to receive(:fetch_for!).with([]).and_return(fetch_result)
      expect(refs).not_to receive(:payloads)

      result = orchestrator(budget: 5).cycle

      expect(result).to include(in_flight: 1, free_slots: 4, error: nil, ingested: { "queued" => 1 })
      expect(branch.ci_runs.pluck(:github_run_id)).to eq([ 1 ])
    end

    it "reserves missing rows while planning the remaining capacity" do
      stub_request(:get, url).with(query: hash_including("status" => "queued"))
        .to_return(status: 200, body: { total_count: 2, workflow_runs: [ api_run(1) ] }.to_json)
      expect(planner).to receive(:plan).with(limit: 3 * PatchCi::Config::PLAN_HEADROOM).and_return([])
      expect(pusher).not_to receive(:push)

      result = orchestrator(budget: 5).cycle

      expect(result).to include(in_flight: 2, free_slots: 3, pushed: 0, error: nil)
    end
  end

  describe "orchestrator limits, heartbeats, shutdown, and worktree isolation" do
    it "only fetches result refs for unrecorded completed non-cancelled runs and excludes skipped runs from ingest and prune" do
      branch = create(:patch_branch, branch_name: "t1_1", pushed_head_sha: "a" * 40)
      queued = PatchCi::GithubClient::Run.new(id: 1, attempt: 1, branch: "t1_1", status: "queued", head_sha: "a" * 40)
      cancelled = PatchCi::GithubClient::Run.new(id: 2, attempt: 1, branch: "t1_1", status: "completed",
                                                 conclusion: "cancelled", head_sha: "a" * 40)
      done_ok = github_run(3)
      done_skipped = github_run(4)
      done_terminal = github_run(5)

      allow(client).to receive(:runs).and_return([ queued, cancelled, done_ok, done_skipped, done_terminal ])
      expect(refs).to receive(:fetch_for!).with([ done_ok, done_skipped, done_terminal ]).and_return(
        PatchCi::ResultRefs::FetchResult.new(
          ok: true,
          skipped_ids: Set[4],
          absent_ids: Set.new,
          terminal_errors: { 5 => "result ref fetch timed out 5 times" },
          selected_refs: { 3 => "refs/hackorum-ci/t1_1/3" }
        )
      )
      expect(refs).to receive(:payloads).with(only: { 3 => "refs/hackorum-ci/t1_1/3" }).and_return({})
      expect(pruner).to receive(:prune!).with(exclude_run_ids: contain_exactly(1, 3, 4)).and_return(0)

      orchestrator.cycle

      expect(PatchCiRun.find_by(github_run_id: 4)).to be_nil
      term = PatchCiRun.find_by(github_run_id: 5)
      expect(term).to have_attributes(status: "infra_error")
      expect(term.payload).to include("terminal_ingest_error" => true, "ingest_error" => /timed out 5 times/)
      expect(PatchCiRun.find_by(github_run_id: 2).status).to eq("cancelled")
      expect(PatchCiRun.find_by(github_run_id: 1).status).to eq("queued")
      expect(branch.reload.latest_ci_run_id).to eq(term.id)
    end

    it "invokes heartbeat after repo refresh, after ingest/prune, between apply and guard_and_push, and after each item" do
      events = []
      topic = create(:topic)
      msg = create(:message, topic: topic, is_patch_submission: true)
      new_row = create(:patch_branch, topic: topic, message: msg)
      plans(PatchCi::Planner::WorkItem.new(kind: :new_version, message: msg))

      allow(master_sync).to receive(:call) do
        events << :refresh
        PatchCi::MasterSync::Result.new(sha: master_sha, fetch_failed: false, mirror_error: nil)
      end
      allow(pruner).to receive(:prune!) do
        events << :prune
        0
      end
      allow(apply_one).to receive(:call) do
        events << :apply
        [ :applied_on_master, new_row ]
      end
      allow(pusher).to receive(:push) do
        events << :push
        true
      end

      orchestrator(heartbeat: -> { events << :heartbeat }).cycle

      expect(events).to eq([ :refresh, :heartbeat, :prune, :heartbeat, :apply, :heartbeat, :push, :heartbeat ])
    end

    it "skips guard_and_push after new_version apply succeeds and skips slug sync when stop is requested" do
      topic = create(:topic)
      msg1 = create(:message, topic: topic, is_patch_submission: true)
      msg2 = create(:message, topic: create(:topic), is_patch_submission: true)
      row1 = create(:patch_branch, topic: topic, message: msg1)
      slug_sync = instance_double(PatchCi::SlugSync)
      stopped = [ false ]

      plans(
        PatchCi::Planner::WorkItem.new(kind: :new_version, message: msg1),
        PatchCi::Planner::WorkItem.new(kind: :new_version, message: msg2)
      )
      allow(apply_one).to receive(:call).with(msg1.id, master_sha: master_sha) do
        stopped[0] = true
        [ :applied_on_master, row1 ]
      end
      expect(pusher).not_to receive(:push)
      expect(slug_sync).not_to receive(:call)

      result = orchestrator(slug_sync: slug_sync, stop_requested: -> { stopped[0] }).cycle

      expect(result[:pushed]).to eq(0)
      expect(result[:slugs_synced]).to be(false)
      expect(apply_one).not_to have_received(:call).with(msg2.id, any_args)
    end

    it "skips remaining apply items in the cycle after an infra failure or unhealthy worktree" do
      msg1 = create(:message, topic: create(:topic), is_patch_submission: true)
      msg2 = create(:message, topic: create(:topic), is_patch_submission: true)
      rebase_row = create(:patch_branch, pushed_at: 1.day.ago)
      backfill_row = create(:patch_branch, pushed_at: nil)

      plans(
        PatchCi::Planner::WorkItem.new(kind: :new_version, message: msg1),
        PatchCi::Planner::WorkItem.new(kind: :new_version, message: msg2),
        PatchCi::Planner::WorkItem.new(kind: :rebase, patch_branch: rebase_row, message: rebase_row.message),
        backfill_item(backfill_row)
      )
      allow(apply_one).to receive(:call).with(msg1.id, master_sha: master_sha).and_return([ :infra_failed, nil ])
      expect(pusher).to receive(:push).with(backfill_row).and_return(true)

      result = nil
      expect { result = orchestrator.cycle }.to output(/infra failure/).to_stderr

      expect(result[:pushed]).to eq(1)
      expect(apply_one).to have_received(:call).once
    end

    it "propagates PushGuard timeout without calling Pusher#skip so the row does not become ci_none" do
      row = create(:patch_branch, pushed_at: nil, ci_status: nil)
      plans(backfill_item(row))
      allow(guard).to receive(:check).with(row).and_raise(PatchBranches::GitRepo::TimeoutError, "git diff timed out")
      expect(pusher).not_to receive(:skip)
      expect(pusher).not_to receive(:push)

      result = nil
      expect { result = orchestrator.cycle }.to output(/1 item\(s\) failed/).to_stderr

      expect(result[:failed]).to eq(1)
      expect(row.reload.ci_status).to be_nil
    end

    it "does not settle attempt 2 from an attempt 1 payload" do
      create(:patch_branch, branch_name: "t1_1", pushed_head_sha: "a" * 40)
      r = github_run(7)
      r.attempt = 2
      r.conclusion = "failure"
      allow(client).to receive(:runs).and_return([ r ])
      allow(refs).to receive(:fetch_for!).and_return(
        PatchCi::ResultRefs::FetchResult.new(
          ok: true, skipped_ids: Set.new, absent_ids: Set.new, terminal_errors: {},
          selected_refs: { 7 => "refs/hackorum-ci/t1_1/7" }
        )
      )
      allow(refs).to receive(:payloads).and_return(7 => { schema: 1, run_id: 7, run_attempt: 1, status: "success" }.to_json)

      orchestrator.cycle
      expect(PatchCiRun.settled_keys([ 7 ])).not_to include([ 7, 2 ])
    end

    it "allows pruning an old cancellation still listed in the runs window" do
      create(:patch_branch, branch_name: "t1_1", pushed_head_sha: "a" * 40)
      r = github_run(7)
      r.attempt = 2
      r.conclusion = "cancelled"
      r.completed_at = (PatchCi::Config::RESULT_REF_KEEP_DAYS + 2).days.ago
      allow(client).to receive(:runs).and_return([ r ])

      o = orchestrator
      o.cycle
      expect(pruner).to receive(:prune!).with(exclude_run_ids: [])
      o.cycle
    end

    it "recovers nil-payload infra_error rows from branch-qualified remote report refs without rerunning CI", :aggregate_failures do
      Dir.mktmpdir do |dir|
        origin_dir = File.join(dir, "origin.git")
        local_dir = File.join(dir, "local")
        _, err, status = Open3.capture3("git", "init", "--bare", "-q", origin_dir)
        raise "git init failed: #{err}" unless status.success?

        origin_repo = PatchBranches::GitRepo.new(origin_dir)
        write_report = lambda do |branch_name, run_id, payload_hash|
          blob = origin_repo.run!("hash-object", "-w", "--stdin", stdin: payload_hash.to_json).stdout.strip
          tree = origin_repo.run!("mktree", stdin: "100644 blob #{blob}\tresult.json\n").stdout.strip
          commit = origin_repo.run!(*PatchCi::CiCommitBuilder::IDENTITY, "commit-tree", tree, "-m", "ci result for run #{run_id}").stdout.strip
          origin_repo.run!("update-ref", "refs/hackorum-ci/#{branch_name}/#{run_id}", commit)
        end

        sha_fail = "1" * 40
        sha_ok = "2" * 40
        digest = "sha256:#{'4' * 64}"
        write_report.call("t53064_2", 52_961_003_844, {
          schema: 1, branch: "t53064_2", run_id: 52_961_003_844, run_attempt: 1,
          head_sha: sha_fail, base_sha: "b" * 40, pg_major: 20, status: "build_failed",
          build: { ok: false, seconds: 159 }, tests: nil, image: nil
        })
        write_report.call("t53140_1", 52_960_128_722, {
          schema: 1, branch: "t53140_1", run_id: 52_960_128_722, run_attempt: 1,
          head_sha: sha_ok, base_sha: "b" * 40, pg_major: 20, status: "success",
          build: { ok: true, seconds: 172 },
          tests: { ok: true, seconds: 312, failed: [], executed: %w[regress/a regress/b] },
          image: { ref: "ghcr.io/hackorum-dev/postgres-patch:t53140", digest: digest }
        })

        _, err, status = Open3.capture3("git", "clone", "-q", origin_dir, local_dir)
        raise "git clone failed: #{err}" unless status.success?

        local_repo = PatchBranches::GitRepo.new(local_dir)
        real_refs = PatchCi::ResultRefs.new(local_repo)
        real_pruner = PatchCi::ResultRefPruner.new(local_repo)

        b_fail = create(:patch_branch, branch_name: "t53064_2", pushed_head_sha: sha_fail, ci_status: "infra_error")
        b_ok = create(:patch_branch, branch_name: "t53140_1", pushed_head_sha: sha_ok, ci_status: "infra_error")
        r_fail = create(:patch_ci_run, patch_branch: b_fail, github_run_id: 52_961_003_844, run_attempt: 1,
                                       head_sha: sha_fail, status: "infra_error", conclusion: "failure",
                                       payload: nil, completed_at: 10.minutes.ago)
        r_ok = create(:patch_ci_run, patch_branch: b_ok, github_run_id: 52_960_128_722, run_attempt: 1,
                                     head_sha: sha_ok, status: "infra_error", conclusion: "success",
                                     payload: nil, completed_at: 10.minutes.ago)
        b_fail.update!(latest_ci_run_id: r_fail.id)
        b_ok.update!(latest_ci_run_id: r_ok.id)
        FeedEvents::Recorder.ci_completed(r_fail)
        FeedEvents::Recorder.ci_completed(r_ok)
        early_ok_event = FeedEvent.find_by!(event_type: FeedEvent::CI_COMPLETED, patch_ci_run_id: r_ok.id)

        gh_runs = [
          PatchCi::GithubClient::Run.new(
            id: 52_961_003_844, attempt: 1, branch: "t53064_2", status: "completed",
            conclusion: "failure", head_sha: sha_fail, completed_at: 10.minutes.ago.iso8601
          ),
          PatchCi::GithubClient::Run.new(
            id: 52_960_128_722, attempt: 1, branch: "t53140_1", status: "completed",
            conclusion: "success", head_sha: sha_ok, completed_at: 10.minutes.ago.iso8601
          )
        ]
        allow(client).to receive(:runs).and_return(gh_runs)

        o = described_class.new(
          client: client, pusher: pusher, guard: guard, apply_one: apply_one,
          result_refs: real_refs, pruner: real_pruner, repo: repo, master_sync: master_sync,
          planner_factory: ->(_state) { planner }
        )

        result = o.cycle

        expect(result[:refs_stale]).to be(false)
        expect(result[:ingested]).to eq("build_failed" => 1, "success" => 1)
        expect(r_fail.reload).to have_attributes(status: "build_failed", pg_major: 20, build_seconds: 159, image_ref: nil)
        expect(r_ok.reload).to have_attributes(
          status: "success", pg_major: 20, build_seconds: 172, test_seconds: 312,
          tests_total: 2, image_ref: "ghcr.io/hackorum-dev/postgres-patch:t53140", image_digest: digest
        )
        expect(b_fail.reload.ci_status).to eq("build_failed")
        expect(b_ok.reload.ci_status).to eq("success")
        expect(PatchCiRun.settled_keys([ 52_961_003_844, 52_960_128_722 ]))
          .to contain_exactly([ 52_961_003_844, 1 ], [ 52_960_128_722, 1 ])
        expect(FeedEvent.exists?(early_ok_event.id)).to be(false)
        replaced_ok_event = FeedEvent.find_by!(event_type: FeedEvent::CI_COMPLETED, patch_ci_run_id: r_ok.id)
        expect(replaced_ok_event).to have_attributes(verdict_changed: true)
        expect(local_repo.rev_parse("refs/hackorum-ci/t53064_2/52961003844")).to be_present
        expect(local_repo.rev_parse("refs/hackorum-ci/t53140_1/52960128722")).to be_present
      end
    end

    it "ingests and settles only the selected report and keeps absent runs unsettled when stale local ref deletion is locked", :aggregate_failures do
      Dir.mktmpdir do |dir|
        origin_dir = File.join(dir, "origin.git")
        local_dir = File.join(dir, "local")
        _, err, status = Open3.capture3("git", "init", "--bare", "-q", origin_dir)
        raise "git init failed: #{err}" unless status.success?

        origin_repo = PatchBranches::GitRepo.new(origin_dir)
        write_report = lambda do |branch_name, run_id, payload_hash|
          blob = origin_repo.run!("hash-object", "-w", "--stdin", stdin: payload_hash.to_json).stdout.strip
          tree = origin_repo.run!("mktree", stdin: "100644 blob #{blob}\tresult.json\n").stdout.strip
          commit = origin_repo.run!(*PatchCi::CiCommitBuilder::IDENTITY, "commit-tree", tree, "-m", "ci result for run #{run_id}").stdout.strip
          origin_repo.run!("update-ref", "refs/hackorum-ci/#{branch_name}/#{run_id}", commit)
        end

        sha_absent = "1" * 40
        sha_current = "2" * 40
        sha_fetched = "3" * 40
        report = lambda do |branch_name, run_id, sha, status_val|
          {
            schema: 1, branch: branch_name, run_id: run_id, run_attempt: 1,
            head_sha: sha, base_sha: "b" * 40, pg_major: 20, status: status_val,
            build: { ok: status_val == "success", seconds: 10 }, tests: nil, image: nil
          }
        end

        # Seed remote and pull locally via wildcard fetch
        write_report.call("t1_1", 901, report.call("t1_1", 901, sha_absent, "success"))
        write_report.call("t2_1", 902, report.call("t2_1", 902, sha_current, "build_failed"))
        write_report.call("z_old", 902, report.call("z_old", 902, sha_current, "success"))
        write_report.call("z_old", 903, report.call("z_old", 903, sha_fetched, "success"))

        _, err, status = Open3.capture3("git", "clone", "-q", origin_dir, local_dir)
        raise "git clone failed: #{err}" unless status.success?

        local_repo = PatchBranches::GitRepo.new(local_dir)
        real_refs = PatchCi::ResultRefs.new(local_repo)
        real_pruner = PatchCi::ResultRefPruner.new(local_repo)
        expect(real_refs.fetch!).to be_success

        # Remote drops t1_1/901 and stale z_old/*, and publishes new t3_1/903
        origin_repo.run!("update-ref", "-d", "refs/hackorum-ci/t1_1/901")
        origin_repo.run!("update-ref", "-d", "refs/hackorum-ci/z_old/902")
        origin_repo.run!("update-ref", "-d", "refs/hackorum-ci/z_old/903")
        write_report.call("t3_1", 903, report.call("t3_1", 903, sha_fetched, "build_failed"))

        # Lock ONLY t1_1/901 so update-ref --stdin aborts deletion of t1_1/901, z_old/902, and z_old/903
        lock = File.join(local_dir, ".git/refs/hackorum-ci/t1_1/901.lock")
        FileUtils.mkdir_p(File.dirname(lock))
        File.write(lock, "locked")

        b_absent = create(:patch_branch, branch_name: "t1_1", pushed_head_sha: sha_absent)
        b_current = create(:patch_branch, branch_name: "t2_1", pushed_head_sha: sha_current)
        b_fetched = create(:patch_branch, branch_name: "t3_1", pushed_head_sha: sha_fetched)

        gh_runs = [
          PatchCi::GithubClient::Run.new(
            id: 901, attempt: 1, branch: "t1_1", status: "completed",
            conclusion: "success", head_sha: sha_absent, completed_at: 5.minutes.ago.iso8601
          ),
          PatchCi::GithubClient::Run.new(
            id: 902, attempt: 1, branch: "t2_1", status: "completed",
            conclusion: "failure", head_sha: sha_current, completed_at: 5.minutes.ago.iso8601
          ),
          PatchCi::GithubClient::Run.new(
            id: 903, attempt: 1, branch: "t3_1", status: "completed",
            conclusion: "failure", head_sha: sha_fetched, completed_at: 5.minutes.ago.iso8601
          )
        ]
        allow(client).to receive(:runs).and_return(gh_runs)

        o = described_class.new(
          client: client, pusher: pusher, guard: guard, apply_one: apply_one,
          result_refs: real_refs, pruner: real_pruner, repo: repo, master_sync: master_sync,
          planner_factory: ->(_state) { planner }
        )

        result = o.cycle

        expect(result[:refs_stale]).to be(false)
        expect(result[:ingested]).to eq("infra_error" => 1, "build_failed" => 2)
        expect(PatchCiRun.find_by!(github_run_id: 901)).to have_attributes(status: "infra_error", payload: nil)
        expect(PatchCiRun.find_by!(github_run_id: 902)).to have_attributes(status: "build_failed")
        expect(PatchCiRun.find_by!(github_run_id: 903)).to have_attributes(status: "build_failed")
        expect(b_absent.reload.ci_status).to eq("infra_error")
        expect(b_current.reload.ci_status).to eq("build_failed")
        expect(b_fetched.reload.ci_status).to eq("build_failed")
        # 902 and 903 settle with their selected verdicts; absent 901 stays unsettled
        expect(PatchCiRun.settled_keys([ 901, 902, 903 ])).to contain_exactly([ 902, 1 ], [ 903, 1 ])
      end
    end
  end
end
