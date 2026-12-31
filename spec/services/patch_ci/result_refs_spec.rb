require "rails_helper"

RSpec.describe PatchCi::ResultRefs do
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
  let(:repo) { PatchBranches::GitRepo.new(@local_dir) }
  let(:refs) { described_class.new(repo) }

  # what CI produces: a commit whose tree holds result.json, under
  # refs/hackorum-ci/<branch>/<run_id>
  def result_ref(name, files, branch = "t1_1")
    full_name = branch ? "#{branch}/#{name}" : name.to_s
    entries = files.map do |path, content|
      blob = origin.run!("hash-object", "-w", "--stdin", stdin: content).stdout.strip
      "100644 blob #{blob}\t#{path}"
    end
    tree = origin.run!("mktree", stdin: entries.join("\n") + "\n").stdout.strip
    commit = origin.run!("commit-tree", tree, "-m", "result").stdout.strip
    origin.run!("update-ref", "refs/hackorum-ci/#{full_name}", commit)
    commit
  end

  def tree_result_ref(name, branch: "t1_1")
    full_name = branch ? "#{branch}/#{name}" : name.to_s
    inner_blob = origin.run!("hash-object", "-w", "--stdin", stdin: "nested").stdout.strip
    inner_tree = origin.run!("mktree", stdin: "100644 blob #{inner_blob}\tinner.txt\n").stdout.strip
    root_tree = origin.run!("mktree", stdin: "040000 tree #{inner_tree}\tresult.json\n").stdout.strip
    commit = origin.run!("commit-tree", root_tree, "-m", "tree result").stdout.strip
    origin.run!("update-ref", "refs/hackorum-ci/#{full_name}", commit)
    commit
  end

  def github_run(id, branch: "t1_1")
    PatchCi::GithubClient::Run.new(id: id, attempt: 1, branch: branch, status: "completed",
                                   conclusion: "success", head_sha: "a" * 40)
  end

  def clone_and_fetch
    fixture.mirror_to(@origin_dir)
    out, err, status = Open3.capture3("git", "clone", "--quiet", @origin_dir, @local_dir)
    raise "clone failed: #{err}#{out}" unless status.success?
    expect(refs.fetch!).to be_success
  end

  def clone_only
    fixture.mirror_to(@origin_dir)
    out, err, status = Open3.capture3("git", "clone", "--quiet", @origin_dir, @local_dir)
    raise "clone failed: #{err}#{out}" unless status.success?
  end

  before { fixture.commit(subject: "base", files: { "README" => "x\n" }) }

  it "checks objects with --batch-check then reads verified blob shas with --batch", :aggregate_failures do
    result_ref(11, "result.json" => %({"run_id":11}))
    result_ref(12, "result.json" => %({"run_id":12}))
    clone_and_fetch
    calls = spy_on_run

    expect(refs.payloads(only: [ 11, 12 ]))
      .to eq(11 => %({"run_id":11}), 12 => %({"run_id":12}))
    expect(calls.map { |call| call[:args].first(2) }).to eq([
      [ "for-each-ref", "--format=%(refname)" ],
      [ "cat-file", "--batch-check" ],
      [ "cat-file", "--batch" ]
    ])

    calls.clear
    expect(refs.payloads(only: [ 12 ])).to eq(12 => %({"run_id":12}))
    check_call = calls.find { |call| call[:args][1] == "--batch-check" }
    batch_call = calls.find { |call| call[:args][1] == "--batch" }
    expect(check_call[:stdin]).to eq("refs/hackorum-ci/t1_1/12:result.json\n")
    expect(batch_call[:stdin].strip).to match(/\A[0-9a-f]{40}\z/)
    expect(refs.payloads(only: [])).to eq({})
  end

  it "keeps byte offsets straight around big and multibyte payloads", :aggregate_failures do
    big = %({"tests":"#{'a' * 10_000}"})
    multibyte = %({"author":"Zsolt Parragi áő€"})
    result_ref(13, "result.json" => big)
    result_ref(14, "result.json" => multibyte)
    result_ref(15, "result.json" => %({"run_id":15}))
    clone_and_fetch

    payloads = refs.payloads(only: [ 13, 14, 15 ])
    expect(payloads[13]).to eq(big)
    expect(payloads[14]).to eq(multibyte)
    expect(payloads[14].encoding).to eq(Encoding::UTF_8)
    expect(payloads[15]).to eq(%({"run_id":15}))
  end

  it "skips refs without result.json or a numeric tail" do
    result_ref(16, "other.txt" => "nothing here\n")
    result_ref("garbage", "result.json" => %({"junk":true}))
    result_ref("18junk", "result.json" => %({"junk":true}))
    result_ref(17, "result.json" => %({"run_id":17}))
    clone_and_fetch

    expect(refs.payloads(only: :all)).to eq(17 => %({"run_id":17}))
  end

  it "reports oversized blobs and non-blob objects as terminal errors without passing them to --batch", :aggregate_failures do
    stub_const("PatchCi::ResultPayload::MAX_BYTES", 1024)
    result_ref(23, "result.json" => "x" * 4096)
    tree_result_ref(25)
    result_ref(24, "result.json" => %({"run_id":24}))
    clone_and_fetch
    calls = spy_on_run

    payloads = refs.payloads(only: [ 23, 24, 25 ])

    expect(payloads[23]).to be_a(described_class::TerminalError)
    expect(payloads[23].message).to include("4096 bytes")
    expect(payloads[25]).to be_a(described_class::TerminalError)
    expect(payloads[25].message).to include("tree")
    expect(payloads[24]).to eq(%({"run_id":24}))

    batch_call = calls.find { |call| call[:args][1] == "--batch" }
    expect(batch_call[:stdin].lines.size).to eq(1)
  end

  it "does not invoke --batch at all when every ref in the slice is rejected by --batch-check" do
    stub_const("PatchCi::ResultPayload::MAX_BYTES", 100)
    result_ref(26, "result.json" => "x" * 500)
    clone_and_fetch
    calls = spy_on_run

    payloads = refs.payloads(only: [ 26 ])

    expect(payloads[26]).to be_a(described_class::TerminalError)
    expect(calls.none? { |call| call[:args][1] == "--batch" }).to be(true)
  end

  it "chunks the batch so only: :all never reads everything at once" do
    (31..35).each { |id| result_ref(id, "result.json" => %({"run_id":#{id}})) }
    clone_and_fetch
    stub_const("#{described_class}::CHUNK", 2)
    calls = spy_on_run

    payloads = refs.payloads(only: :all)

    expect(payloads.keys).to match_array(31..35)
    expect(calls.count { |call| call[:args][1] == "--batch" }).to eq(3)
    expect(calls.count { |call| call[:args][1] == "--batch-check" }).to eq(3)
  end

  it "raises when the ref listing fails" do
    clone_and_fetch
    allow(repo).to receive(:run).with("for-each-ref", any_args)
                               .and_return(PatchBranches::GitRepo::Result.new("", "boom", 1))

    expect { refs.payloads(only: :all) }
      .to raise_error(described_class::ReadError, /for-each-ref failed/)
  end

  it "rejects only: nil and invalid only: shapes so a missing window cannot mean everything", :aggregate_failures do
    expect { refs.payloads(only: nil) }.to raise_error(ArgumentError, /:all/)
    expect { refs.payloads(only: 123) }.to raise_error(ArgumentError, /:all/)
    expect { refs.payloads(only: { 0 => "refs/hackorum-ci/t1_1/0" }) }.to raise_error(ArgumentError)
    expect { refs.payloads(only: { -5 => "refs/hackorum-ci/t1_1/-5" }) }.to raise_error(ArgumentError)
    expect { refs.payloads(only: { 11 => "t1_1" }) }.to raise_error(ArgumentError)
    expect { refs.payloads(only: { 11 => "refs/hackorum-ci/11" }) }.to raise_error(ArgumentError)
    expect { refs.payloads(only: { 11 => "refs/hackorum-ci/t1_1/12" }) }.to raise_error(ArgumentError)
    expect { refs.payloads(only: { 11 => "refs/hackorum-ci/t1_1/11", "11" => "refs/hackorum-ci/t2_1/11" }) }
      .to raise_error(ArgumentError, /duplicate/)
  end

  it "reads only the selected full ref without scanning other same-ID refs when given a ref map", :aggregate_failures do
    result_ref(41, { "result.json" => %({"run_id":41,"selected":true}) }, "t1_1")
    result_ref(41, { "result.json" => %({"run_id":41,"stale":true}) }, "z_old")
    tree_result_ref(42, branch: "z_old")
    result_ref(42, { "result.json" => %({"run_id":42,"selected":true}) }, "t1_1")
    result_ref(43, { "other.txt" => "no report\n" }, "t1_1")
    result_ref(43, { "result.json" => %({"run_id":43,"stale":true}) }, "z_old")
    clone_and_fetch
    calls = spy_on_run

    payloads = refs.payloads(only: {
      41 => "refs/hackorum-ci/t1_1/41",
      42 => "refs/hackorum-ci/t1_1/42",
      43 => "refs/hackorum-ci/t1_1/43"
    })

    expect(payloads).to eq(
      41 => %({"run_id":41,"selected":true}),
      42 => %({"run_id":42,"selected":true})
    )
    expect(calls.none? { |c| c[:cmd] == "for-each-ref" }).to be(true)
    check_call = calls.find { |c| c[:args][1] == "--batch-check" }
    expect(check_call[:stdin]).to eq(
      "refs/hackorum-ci/t1_1/41:result.json\nrefs/hackorum-ci/t1_1/42:result.json\nrefs/hackorum-ci/t1_1/43:result.json\n"
    )
  end

  it "skips ambiguous run IDs and stray flat refs on non-targeted payloads after wildcard fetch", :aggregate_failures do
    result_ref(81, { "result.json" => %({"run_id":81,"branch":"t1_1"}) }, "t1_1")
    result_ref(81, { "result.json" => %({"run_id":81,"branch":"z_old"}) }, "z_old")
    result_ref(82, { "result.json" => %({"run_id":82,"branch":"t2_1"}) }, "t2_1")
    result_ref(83, { "result.json" => %({"run_id":83,"flat":true}) }, nil)
    result_ref(84, { "result.json" => %({"run_id":84,"branch":"t4_1"}) }, "t4_1")
    result_ref(84, { "result.json" => %({"run_id":84,"flat":true}) }, nil)
    clone_and_fetch
    calls = spy_on_run

    expect(refs.payloads(only: :all)).to eq(82 => %({"run_id":82,"branch":"t2_1"}))
    check_call = calls.find { |c| c[:args][1] == "--batch-check" }
    expect(check_call[:stdin]).to eq("refs/hackorum-ci/t2_1/82:result.json\n")

    expect(refs.payloads(only: [ 81, 82, 83, 84, 0, -5 ])).to eq(82 => %({"run_id":82,"branch":"t2_1"}))
    expect(refs.payloads(only: [ 81 ])).to eq({})
    expect(refs.payloads(only: [ 0, -5 ])).to eq({})
  end

  describe "abnormal batch output" do
    before do
      result_ref(51, "result.json" => %({"run_id":51}))
      clone_and_fetch
    end

    def stub_batch(stdout, exitstatus = 0)
      result = PatchBranches::GitRepo::Result.new(stdout.b, "boom".b, exitstatus)
      allow(repo).to receive(:run).and_wrap_original do |original, *args, **opts|
        args[0] == "cat-file" && args[1] == "--batch" ? result : original.call(*args, **opts)
      end
    end

    it "raises on nonzero exit, truncated stream and dangling header", :aggregate_failures do
      stub_batch("", 128)
      expect { refs.payloads(only: :all) }.to raise_error(described_class::ReadError, /cat-file failed/)
      stub_batch("")
      expect { refs.payloads(only: :all) }.to raise_error(described_class::ReadError, /truncated/)
      stub_batch("#{'0' * 40} blob 100\nshort\n")
      expect { refs.payloads(only: :all) }.to raise_error(described_class::ReadError, /dangling/)
    end
  end

  describe "#fetch_for!" do
    it "fetches only wanted branch-qualified refs, skips up-to-date local refs, and force-updates orphan re-runs", :aggregate_failures do
      result_ref(101, { "result.json" => %({"run_id":101,"v":1}) }, "t53064_2")
      result_ref(102, { "result.json" => %({"run_id":102}) }, "t53140_1")
      result_ref(106, { "result.json" => %({"run_id":106}) }, "feat/sub")
      clone_only

      run101 = github_run(101, branch: "t53064_2")
      run106 = github_run(106, branch: "feat/sub")
      first = refs.fetch_for!([ run101, run106 ])
      expect(first).to be_success
      expect(first.selected_refs).to eq(
        101 => "refs/hackorum-ci/t53064_2/101",
        106 => "refs/hackorum-ci/feat/sub/106"
      )
      expect(refs.payloads(only: first.selected_refs)).to eq(
        101 => %({"run_id":101,"v":1}),
        106 => %({"run_id":106})
      )

      # second call skips already up-to-date ref 101 without calling git fetch
      calls = spy_on_run
      second = refs.fetch_for!([ run101 ])
      expect(second).to be_success
      expect(second.selected_refs).to eq(101 => "refs/hackorum-ci/t53064_2/101")
      expect(calls.none? { |c| c[:cmd] == "fetch" }).to be(true)

      # orphan re-run replaces ref 101 on remote; force refspec updates local ref
      result_ref(101, { "result.json" => %({"run_id":101,"v":2}) }, "t53064_2")
      FileUtils.rm_rf(@origin_dir)
      fixture.mirror_to(@origin_dir)
      third = refs.fetch_for!([ run101 ])
      expect(third).to be_success
      expect(third.selected_refs).to eq(101 => "refs/hackorum-ci/t53064_2/101")
      expect(refs.payloads(only: third.selected_refs)).to eq(101 => %({"run_id":101,"v":2}))
    end

    it "selects no report for mismatched, missing, blank, or invalid branches, bare IDs, or non-positive IDs", :aggregate_failures do
      result_ref(105, { "result.json" => %({"run_id":105,"branch":"t1_1"}) }, "t1_1")
      result_ref(105, { "result.json" => %({"run_id":105,"branch":"t2_1"}) }, "t2_1")
      clone_only

      # fetch valid branch locally first so we verify bare/blank/invalid inputs do not delete it
      initial = refs.fetch_for!({ 105 => "t1_1" })
      expect(initial.selected_refs).to eq(105 => "refs/hackorum-ci/t1_1/105")

      # Wrong branch reports absent and selects nothing
      wrong = refs.fetch_for!({ 105 => "t99999_1" })
      expect(wrong).to be_success
      expect(wrong.absent_ids).to include(105)
      expect(wrong.selected_refs).to be_empty

      # Re-fetch t1_1/105 locally to test bare/blank/nil/invalid inputs
      expect(refs.fetch_for!({ 105 => "t1_1" }).selected_refs).to eq(105 => "refs/hackorum-ci/t1_1/105")

      [
        [ 105 ],
        [ github_run(105, branch: nil) ],
        [ github_run(105, branch: "") ],
        { 105 => nil },
        { 105 => "" },
        { 105 => "bad..branch" }
      ].each do |target|
        calls = spy_on_run
        res = refs.fetch_for!(target)
        expect(res).to be_success
        expect(res.absent_ids).to include(105)
        expect(res.selected_refs).to be_empty
        expect(calls.none? { |c| c[:cmd] == "ls-remote" }).to be(true)
        expect(repo.rev_parse("refs/hackorum-ci/t1_1/105")).to be_present
      end

      # Non-positive run IDs are ignored without running ls-remote
      calls = spy_on_run
      non_pos = refs.fetch_for!({ 0 => "t1_1", -5 => "t1_1", "abc" => "t1_1" })
      expect(non_pos).to be_success
      expect(non_pos.absent_ids).to be_empty
      expect(non_pos.selected_refs).to be_empty
      expect(calls.none? { |c| c[:cmd] == "ls-remote" }).to be(true)
    end

    it "keeps targeted reads bound to the selected ref when a stale local ref is locked (already current and newly fetched)", :aggregate_failures do
      # Case 1: already-current selected ref t5_1/900 alongside locked stale z_old/900
      result_ref(900, { "result.json" => %({"run_id":900,"v":"selected"}) }, "t5_1")
      result_ref(900, { "result.json" => %({"run_id":900,"v":"stale"}) }, "z_old")
      # Case 2: newly fetched selected ref t5_1/911 alongside locked stale z_old/911
      result_ref(911, { "result.json" => %({"run_id":911,"v":"stale"}) }, "z_old")
      clone_and_fetch

      origin.run!("update-ref", "-d", "refs/hackorum-ci/z_old/900")
      origin.run!("update-ref", "-d", "refs/hackorum-ci/z_old/911")
      result_ref(911, { "result.json" => %({"run_id":911,"v":"new"}) }, "t5_1")
      FileUtils.rm_rf(@origin_dir)
      fixture.mirror_to(@origin_dir)

      [ "z_old/900", "z_old/911" ].each do |rel|
        lock = File.join(@local_dir, ".git/refs/hackorum-ci/#{rel}.lock")
        FileUtils.mkdir_p(File.dirname(lock))
        File.write(lock, "locked")
      end

      res = refs.fetch_for!([ github_run(900, branch: "t5_1"), github_run(911, branch: "t5_1") ])
      expect(res).to be_success
      expect(res.selected_refs).to eq(
        900 => "refs/hackorum-ci/t5_1/900",
        911 => "refs/hackorum-ci/t5_1/911"
      )
      expect(repo.rev_parse("refs/hackorum-ci/z_old/900")).to be_present
      expect(repo.rev_parse("refs/hackorum-ci/z_old/911")).to be_present
      expect(refs.payloads(only: res.selected_refs)).to eq(
        900 => %({"run_id":900,"v":"selected"}),
        911 => %({"run_id":911,"v":"new"})
      )
      # Non-targeted bare-ID read refuses the ambiguous IDs instead of returning stale z_old
      expect(refs.payloads(only: [ 900, 911 ])).to eq({})
    end

    it "survives cross-run transactional lock failure and timed-out stale deletion without reading stale or absent refs", :aggregate_failures do
      result_ref(101, { "result.json" => %({"run_id":101,"stale":true}) }, "t1_1")
      result_ref(102, { "result.json" => %({"run_id":102,"selected":true}) }, "t2_1")
      result_ref(102, { "result.json" => %({"run_id":102,"stale":true}) }, "z_old")
      clone_and_fetch

      origin.run!("update-ref", "-d", "refs/hackorum-ci/t1_1/101")
      origin.run!("update-ref", "-d", "refs/hackorum-ci/z_old/102")
      FileUtils.rm_rf(@origin_dir)
      fixture.mirror_to(@origin_dir)

      # Lock ONLY absent run 101's ref so update-ref --stdin aborts deletion of z_old/102 too
      lock = File.join(@local_dir, ".git/refs/hackorum-ci/t1_1/101.lock")
      FileUtils.mkdir_p(File.dirname(lock))
      File.write(lock, "locked")

      res = refs.fetch_for!({ 101 => "t1_1", 102 => "t2_1" })
      expect(res).to be_success
      expect(res.absent_ids).to include(101)
      expect(res.selected_refs).to eq(102 => "refs/hackorum-ci/t2_1/102")
      expect(repo.rev_parse("refs/hackorum-ci/t1_1/101")).to be_present
      expect(repo.rev_parse("refs/hackorum-ci/z_old/102")).to be_present
      expect(refs.payloads(only: res.selected_refs)).to eq(102 => %({"run_id":102,"selected":true}))

      # Simulate timed-out update-ref --stdin on the same stale refs
      FileUtils.rm_f(lock)
      allow(repo).to receive(:run).and_wrap_original do |orig, *args, **opts|
        if args[0] == "update-ref"
          PatchBranches::GitRepo::Result.new("", "timed out", nil, true, nil)
        else
          orig.call(*args, **opts)
        end
      end

      timed = refs.fetch_for!({ 101 => "t1_1", 102 => "t2_1" })
      expect(timed).to be_success
      expect(timed.absent_ids).to include(101)
      expect(timed.selected_refs).to eq(102 => "refs/hackorum-ci/t2_1/102")
      expect(refs.payloads(only: timed.selected_refs)).to eq(102 => %({"run_id":102,"selected":true}))
    end

    it "backs off 5m, 15m, 45m, 2h on full 30s timeouts and settles on the 5th timeout" do
      now = Time.utc(2026, 12, 1, 12, 0, 0)
      clock = [ now ]
      tracked = described_class.new(repo, now: -> { clock[0] })

      sha = "a" * 40
      ok_local = PatchBranches::GitRepo::Result.new("", "", 0)
      ok_ls = PatchBranches::GitRepo::Result.new("#{sha}\trefs/hackorum-ci/t7_1/77\n", "", 0)
      timed_out = PatchBranches::GitRepo::Result.new("", "timed out", nil, true, nil)

      allow(repo).to receive(:run).with("for-each-ref", "--format=%(refname) %(objectname)", anything).and_return(ok_local)
      allow(repo).to receive(:run).with("ls-remote", "origin", "refs/hackorum-ci/t7_1/77", timeout: 120).and_return(ok_ls)
      allow(repo).to receive(:run).with("fetch", "--quiet", "origin", "+refs/hackorum-ci/t7_1/77:refs/hackorum-ci/t7_1/77", timeout: 30)
                                  .and_return(timed_out)

      target = [ github_run(77, branch: "t7_1") ]

      # Strike 1 -> 5m pause
      r1 = tracked.fetch_for!(target)
      expect(r1.skipped_ids).to include(77)
      expect(r1.terminal_errors).to be_empty

      # Inside 5m pause -> skipped without fetching
      clock[0] += 4.minutes
      r1_wait = tracked.fetch_for!(target)
      expect(r1_wait.skipped_ids).to include(77)
      expect(repo).to have_received(:run).with("fetch", "--quiet", "origin", "+refs/hackorum-ci/t7_1/77:refs/hackorum-ci/t7_1/77", timeout: 30).once

      # Strikes 2, 3, 4 after 5m, 15m, 45m
      [ 1.minute, 15.minutes, 45.minutes ].each do |delta|
        clock[0] += delta
        res = tracked.fetch_for!(target)
        expect(res.skipped_ids).to include(77)
        expect(res.terminal_errors).to be_empty
      end

      # Still waiting before 2h pause elapses
      clock[0] += 119.minutes
      expect(tracked.fetch_for!(target).terminal_errors).to be_empty

      # Strike 5 after 2h pause -> terminal error!
      clock[0] += 1.minute
      r5 = tracked.fetch_for!(target)
      expect(r5.skipped_ids).not_to include(77)
      expect(r5.terminal_errors[77]).to include("timed out 5 times")
    end

    it "resets timeout strikes when remote_sha changes and does not count non-timeout errors toward 5-strike settlement" do
      now = Time.utc(2026, 12, 1, 12, 0, 0)
      clock = [ now ]
      tracked = described_class.new(repo, now: -> { clock[0] })

      ok_local = PatchBranches::GitRepo::Result.new("", "", 0)
      sha1 = "a" * 40
      sha2 = "b" * 40
      current_sha = [ sha1 ]
      allow(repo).to receive(:run).with("for-each-ref", "--format=%(refname) %(objectname)", anything).and_return(ok_local)
      allow(repo).to receive(:run).with("ls-remote", "origin", "refs/hackorum-ci/t8_1/88", timeout: 120) do
        PatchBranches::GitRepo::Result.new("#{current_sha[0]}\trefs/hackorum-ci/t8_1/88\n", "", 0)
      end

      non_timeout = PatchBranches::GitRepo::Result.new("", "network error", 128, false, nil)
      allow(repo).to receive(:run).with("fetch", "--quiet", "origin", "+refs/hackorum-ci/t8_1/88:refs/hackorum-ci/t8_1/88", timeout: 30)
                                  .and_return(non_timeout)

      target = { 88 => "t8_1" }

      # 6 non-timeout failures still never settle terminally, always skip with backoff
      6.times do
        res = tracked.fetch_for!(target)
        expect(res.skipped_ids).to include(88)
        expect(res.terminal_errors).to be_empty
        clock[0] += 3.hours
      end

      # Now switch to timeout strikes and verify remote_sha change resets them
      timed_out = PatchBranches::GitRepo::Result.new("", "timed out", nil, true, nil)
      allow(repo).to receive(:run).with("fetch", "--quiet", "origin", "+refs/hackorum-ci/t8_1/88:refs/hackorum-ci/t8_1/88", timeout: 30)
                                  .and_return(timed_out)
      4.times do
        tracked.fetch_for!(target)
        clock[0] += 3.hours
      end
      current_sha[0] = sha2
      res = tracked.fetch_for!(target)
      expect(res.terminal_errors).to be_empty
      expect(res.skipped_ids).to include(88)
    end

    it "falls back from a failed batch fetch to individual fetches and defers when <30s remains" do
      now = Time.utc(2026, 12, 1, 12, 0, 0)
      tracked = described_class.new(repo, now: -> { now })

      ok_local = PatchBranches::GitRepo::Result.new("", "", 0)
      ls_out = "#{'a' * 40}\trefs/hackorum-ci/t1_1/1\n#{'b' * 40}\trefs/hackorum-ci/t2_1/2\n#{'c' * 40}\trefs/hackorum-ci/t3_1/3\n"
      ok_ls = PatchBranches::GitRepo::Result.new(ls_out, "", 0)
      ok = PatchBranches::GitRepo::Result.new("", "", 0)
      timed_out = PatchBranches::GitRepo::Result.new("", "timed out", nil, true, nil)

      allow(repo).to receive(:run).with("for-each-ref", "--format=%(refname) %(objectname)", anything).and_return(ok_local)
      allow(repo).to receive(:run).with("ls-remote", "origin", "refs/hackorum-ci/t1_1/1", "refs/hackorum-ci/t2_1/2", "refs/hackorum-ci/t3_1/3", timeout: 120)
                                  .and_return(ok_ls)
      allow(repo).to receive(:run).with("fetch", "--quiet", "origin",
                                        "+refs/hackorum-ci/t1_1/1:refs/hackorum-ci/t1_1/1",
                                        "+refs/hackorum-ci/t2_1/2:refs/hackorum-ci/t2_1/2",
                                        "+refs/hackorum-ci/t3_1/3:refs/hackorum-ci/t3_1/3", timeout: 120)
                                  .and_return(timed_out)

      # Simulate monotonic clock advancing so run 1 succeeds, run 2 times out, and run 3 sees <30s left
      mono = [ 1000.0 ]
      allow(PatchBranches::GitRepo).to receive(:monotonic_now) { mono[0] }
      allow(repo).to receive(:run).with("fetch", "--quiet", "origin", "+refs/hackorum-ci/t1_1/1:refs/hackorum-ci/t1_1/1", timeout: 30) do
        mono[0] += 5.0
        ok
      end
      allow(repo).to receive(:run).with("fetch", "--quiet", "origin", "+refs/hackorum-ci/t2_1/2:refs/hackorum-ci/t2_1/2", timeout: 30) do
        mono[0] += 95.0 # only 20s left out of 120s -> run 3 must be deferred
        timed_out
      end

      res = tracked.fetch_for!([ github_run(1, branch: "t1_1"), github_run(2, branch: "t2_1"), github_run(3, branch: "t3_1") ])

      expect(res).to be_success
      expect(res.skipped_ids).to contain_exactly(2, 3)
      expect(res.selected_refs).to eq(1 => "refs/hackorum-ci/t1_1/1")
      expect(repo).not_to have_received(:run).with("fetch", "--quiet", "origin", "+refs/hackorum-ci/t3_1/3:refs/hackorum-ci/t3_1/3", any_args)
    end

    it "prunes stale local branch-qualified refs when absent on remote and stray flat refs when remote is branch-qualified", :aggregate_failures do
      result_ref(101, { "result.json" => %({"run_id":101,"run_attempt":1}) }, "t53064_2")
      result_ref(102, { "result.json" => %({"run_id":102,"run_attempt":1}) }, "t53140_1")
      result_ref(102, { "result.json" => %({"run_id":102,"stale":true}) }, nil)
      clone_and_fetch
      PatchBranches::GitRepo.new(@origin_dir).run!("update-ref", "-d", "refs/hackorum-ci/t53064_2/101")
      PatchBranches::GitRepo.new(@origin_dir).run!("update-ref", "-d", "refs/hackorum-ci/102")

      res = refs.fetch_for!({ 101 => "t53064_2", 102 => "t53140_1" })
      expect(res).to be_success
      expect(res.absent_ids).to include(101)
      expect(res.selected_refs).to eq(102 => "refs/hackorum-ci/t53140_1/102")
      expect(repo.rev_parse("refs/hackorum-ci/t53064_2/101")).to be_nil
      expect(repo.rev_parse("refs/hackorum-ci/102")).to be_nil
      expect(repo.rev_parse("refs/hackorum-ci/t53140_1/102")).to be_present
      expect(refs.payloads(only: res.selected_refs)).to eq(102 => %({"run_id":102,"run_attempt":1}))
    end

    it "measures backoff pause from when the individual timeout finishes" do
      t = Time.utc(2026, 12, 1)
      tracked = described_class.new(repo, now: -> { t })
      count = 0
      allow(repo).to receive(:run) do |cmd, *_args, **_opts|
        case cmd
        when "for-each-ref" then PatchBranches::GitRepo::Result.new("", "", 0)
        when "ls-remote" then PatchBranches::GitRepo::Result.new("#{'a' * 40}\trefs/hackorum-ci/t7_1/77\n", "", 0)
        when "fetch"
          count += 1
          t += 30
          PatchBranches::GitRepo::Result.new("", "timed out", nil, true)
        end
      end

      tracked.fetch_for!({ 77 => "t7_1" })
      t += 271
      tracked.fetch_for!({ 77 => "t7_1" })
      expect(count).to eq(1)
    end
  end

  it "reports a submodule object at result.json (git 2.56+ batch-check output without size) as a terminal error" do
    result_ref(61, "result.json" => %({"run_id":61}))
    clone_and_fetch
    allow(repo).to receive(:run).and_wrap_original do |orig, *args, **opts|
      if args[0] == "cat-file" && args[1] == "--batch-check"
        PatchBranches::GitRepo::Result.new("#{'1' * 40} submodule\n", "", 0)
      else
        orig.call(*args, **opts)
      end
    end

    payloads = refs.payloads(only: [ 61 ])
    expect(payloads[61]).to be_a(described_class::TerminalError)
    expect(payloads[61].message).to include("submodule")
  end

  def spy_on_run
    calls = []
    allow(repo).to receive(:run).and_wrap_original do |original, *args, **opts|
      calls << { cmd: args.first, args: args, stdin: opts[:stdin] }
      original.call(*args, **opts)
    end
    calls
  end
end
