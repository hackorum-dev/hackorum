require "rails_helper"

RSpec.describe PatchCi::ResultRefPruner do
  around do |example|
    Dir.mktmpdir do |dir|
      @work_dir = File.join(dir, "origin-work")
      @origin_dir = File.join(dir, "origin.git")
      @local_dir = File.join(dir, "local")
      example.run
    end
  end

  let(:fixture) { GitFixtureRepo.new(@work_dir) }
  let(:origin) { PatchBranches::GitRepo.new(@work_dir) }
  let(:remote) { PatchBranches::GitRepo.new(@origin_dir) }
  let(:repo) { PatchBranches::GitRepo.new(@local_dir) }
  let(:pruner) { described_class.new(repo) }

  def ci_ref(name, content = %({"ok":true}), branch: "t1_1")
    full_name = branch ? "#{branch}/#{name}" : name.to_s
    blob = origin.run!("hash-object", "-w", "--stdin", stdin: content).stdout.strip
    tree = origin.run!("mktree", stdin: "100644 blob #{blob}\tresult.json\n").stdout.strip
    commit = origin.run!("commit-tree", tree, "-m", "result").stdout.strip
    origin.run!("update-ref", "refs/hackorum-ci/#{full_name}", commit)
  end

  def clone_and_fetch
    fixture.mirror_to(@origin_dir)
    out, err, status = Open3.capture3("git", "clone", "--quiet", @origin_dir, @local_dir)
    raise "clone failed: #{err}#{out}" unless status.success?
    expect(PatchCi::ResultRefs.new(repo).fetch!).to be_success
  end

  def ingested_run(run_id, **attrs)
    create(:patch_ci_run, github_run_id: run_id, status: "success",
                          payload: { "status" => "success" },
                          completed_at: 30.days.ago, **attrs)
  end

  def ref_present?(git_repo, name, branch: "t1_1")
    full_name = branch ? "#{branch}/#{name}" : name.to_s
    !git_repo.rev_parse("refs/hackorum-ci/#{full_name}").nil?
  end

  before { fixture.commit(subject: "base", files: { "README" => "x\n" }) }

  it "deletes refs only for ingested, terminal runs past the retention window", :aggregate_failures do
    [ 41, 42, "garbage", 43, 44, 45, 50, 51 ].each { |name| ci_ref(name) }
    clone_and_fetch
    ingested_run(41)
    ingested_run(43, status: "running", completed_at: nil)
    ingested_run(44, payload: nil)
    ingested_run(45, completed_at: 1.day.ago)
    ingested_run(50, status: "infra_error", payload: { "ingest_error" => "malformed json" })
    ingested_run(51)
    create(:patch_ci_run, github_run_id: 51, run_attempt: 2, status: "running",
                          payload: nil, completed_at: nil)

    expect(pruner.prune!).to eq(1)
    expect(ref_present?(remote, 41)).to be(false)
    expect(ref_present?(repo, 41)).to be(false)
    # 42: no run row, 43: not terminal, 44: payload not ingested, 45: inside the
    # retention window, 50: only an ingest_error marker, 51: another attempt live
    [ 42, "garbage", 43, 44, 45, 50, 51 ].each do |name|
      expect(ref_present?(remote, name)).to be(true), "ref #{name} was pruned"
    end
  end

  it "respects the limit" do
    ci_ref(46)
    ci_ref(47)
    clone_and_fetch
    ingested_run(46)
    ingested_run(47)

    expect(pruner.prune!(limit: 1)).to eq(1)
    expect([ ref_present?(remote, 46), ref_present?(remote, 47) ]).to contain_exactly(true, false)
  end

  it "keeps the local ref when the remote delete fails" do
    ci_ref(48)
    clone_and_fetch
    ingested_run(48)
    repo.run!("remote", "set-url", "origin", "/nonexistent/remote.git")

    expect(pruner.prune!).to eq(0)
    expect(ref_present?(repo, 48)).to be(true)
  end

  it "does nothing without any result refs" do
    clone_and_fetch
    ingested_run(49)

    expect(pruner.prune!).to eq(0)
  end

  it "excludes run ids observed as unsettled or deferred in the current cycle" do
    ci_ref(60)
    clone_and_fetch
    ingested_run(60)

    expect(pruner.prune!(exclude_run_ids: [ 60 ])).to eq(0)
    expect(ref_present?(remote, 60)).to be(true)
  end

  it "applies settled status and retention to the newest run_attempt, allowing cancelled newest attempts" do
    [ 61, 62, 63 ].each { |id| ci_ref(id) }
    clone_and_fetch

    # 61: attempt 1 settled old, attempt 2 cancelled recent -> NOT pruned yet
    ingested_run(61, run_attempt: 1, completed_at: 30.days.ago)
    create(:patch_ci_run, github_run_id: 61, run_attempt: 2, status: "cancelled",
                          payload: nil, completed_at: 1.day.ago)

    # 62: attempt 1 settled old, attempt 2 cancelled old -> PRUNED
    ingested_run(62, run_attempt: 1, completed_at: 30.days.ago)
    create(:patch_ci_run, github_run_id: 62, run_attempt: 2, status: "cancelled",
                          payload: nil, completed_at: 20.days.ago)

    # 63: attempt 1 settled old, attempt 2 unsettled ingest_error old -> NOT pruned
    ingested_run(63, run_attempt: 1, completed_at: 30.days.ago)
    create(:patch_ci_run, github_run_id: 63, run_attempt: 2, status: "infra_error",
                          payload: { "ingest_error" => "malformed json" }, completed_at: 20.days.ago)

    expect(pruner.prune!).to eq(1)
    expect(ref_present?(remote, 62)).to be(false)
    expect(ref_present?(remote, 61)).to be(true)
    expect(ref_present?(remote, 63)).to be(true)
  end

  it "prunes remote-only branch-qualified terminal-ingest-error refs once and sets ref_pruned marker" do
    ci_ref(70, branch: "t70_1")
    fixture.mirror_to(@origin_dir)
    # clone WITHOUT fetching refs/hackorum-ci/t70_1/70 so it is remote-only (like after a fetch timeout)
    out, err, status = Open3.capture3("git", "clone", "--quiet", @origin_dir, @local_dir)
    raise "clone failed: #{err}#{out}" unless status.success?

    branch = create(:patch_branch, branch_name: "t70_1")
    run = create(:patch_ci_run, patch_branch: branch, github_run_id: 70, status: "infra_error",
                                payload: { "ingest_error" => "fetch timed out 5 times",
                                           "terminal_ingest_error" => true },
                                completed_at: 20.days.ago)

    expect(ref_present?(remote, 70, branch: "t70_1")).to be(true)
    expect(ref_present?(repo, 70, branch: "t70_1")).to be(false)

    expect(pruner.prune!).to eq(1)
    expect(ref_present?(remote, 70, branch: "t70_1")).to be(false)
    expect(run.reload.payload["ref_pruned"]).to be(true)

    # second run must NOT pick it up again or starve DEFAULT_LIMIT
    expect(pruner.prune!).to eq(0)
  end

  it "deletes all local and remote refs when multiple paths exist for the same pruned run_id" do
    ci_ref(75, branch: "t75_1")
    ci_ref(75, branch: nil)
    clone_and_fetch
    branch = create(:patch_branch, branch_name: "t75_1")
    ingested_run(75, patch_branch: branch)

    expect(pruner.prune!).to eq(1)
    expect(ref_present?(remote, 75, branch: "t75_1")).to be(false)
    expect(ref_present?(remote, 75, branch: nil)).to be(false)
    expect(ref_present?(repo, 75, branch: "t75_1")).to be(false)
    expect(ref_present?(repo, 75, branch: nil)).to be(false)
  end

  it "keeps refs for runs still waiting for branch promotion outside the polling window" do
    ci_ref(71, branch: "t71_1")
    ci_ref(72, branch: "t72_1")
    ci_ref(73, branch: "t73_1")
    clone_and_fetch
    # 72 is remote-only (like after a fetch timeout)
    repo.run!("update-ref", "-d", "refs/hackorum-ci/t72_1/72")

    sha = "a" * 40
    b1 = create(:patch_branch, branch_name: "t71_1", pushed_head_sha: sha, latest_ci_run_id: nil)
    b2 = create(:patch_branch, branch_name: "t72_1", pushed_head_sha: sha, latest_ci_run_id: nil)
    b3 = create(:patch_branch, branch_name: "t73_1", pushed_head_sha: sha, latest_ci_run_id: nil)

    r1 = ingested_run(71, patch_branch: b1, head_sha: sha, run_attempt: 1,
                          status: "infra_error",
                          payload: { "ingest_error" => "too large", "terminal_ingest_error" => true })
    ingested_run(72, patch_branch: b2, head_sha: sha, run_attempt: 1,
                     status: "infra_error",
                     payload: { "ingest_error" => "fetch timed out", "terminal_ingest_error" => true })
    ingested_run(73, patch_branch: b3, head_sha: sha, run_attempt: 1,
                     status: "success", payload: { "status" => "success" })

    expect(PatchCiRun.settled_keys([ 71, 72, 73 ])).to be_empty
    expect(pruner.prune!).to eq(0)
    { 71 => "t71_1", 72 => "t72_1", 73 => "t73_1" }.each do |id, branch_name|
      expect(ref_present?(remote, id, branch: branch_name)).to be(true)
    end

    # Once promoted (b1) or pushed past sha (b2, b3), all three become prunable
    b1.update!(latest_ci_run_id: r1.id)
    b2.update!(pushed_head_sha: "b" * 40)
    b3.update!(pushed_head_sha: "c" * 40)
    expect(pruner.prune!).to eq(3)
    { 71 => "t71_1", 72 => "t72_1", 73 => "t73_1" }.each do |id, branch_name|
      expect(ref_present?(remote, id, branch: branch_name)).to be(false)
    end
  end
end
