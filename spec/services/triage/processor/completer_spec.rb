require "rails_helper"
require "tmpdir"
require "open3"

RSpec.describe Triage::Processor::Completer do
  let(:tmp) { Dir.mktmpdir("completer") }
  let(:root) { File.join(tmp, "root") }
  let(:mirror) { File.join(root, "repo.git") }
  let(:work) { File.join(tmp, "work") }
  let(:remote) { File.join(tmp, "remote") }
  let(:paths) { Triage::Processor::Paths.new(root: root, topic_id: 7, run_id: "r-1").create! }
  let(:config) { Triage::Processor::Config.new(config_values) }
  let(:config_values) do
    Triage::Processor::Config.load.then do |c|
      Triage::Processor::Config::CHECKS.keys.reject { |k| k == :model }.to_h { |k| [ k, c.public_send(k) ] }.merge(patch_remote: remote)
    end
  end
  let(:completer) { described_class.new(root: root, config: config) }
  let(:job) { paths.job_dir }
  let(:first_at) { "2025-01-10T12:00:00Z" }
  let(:title) { "BUG #18900: crash in foo" }
  let(:patch_branches) { [] }
  let(:shas) { {} }
  let(:isolated_env) do
    { "HOME" => tmp, "GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_CONFIG_NOSYSTEM" => "1" }
  end

  around do |example|
    saved = isolated_env.keys.to_h { |k| [ k, ENV[k] ] }
    isolated_env.each { |k, v| ENV[k] = v }
    begin
      example.run
    ensure
      saved.each { |k, v| ENV[k] = v }
    end
  end

  def sh(*args, chdir: tmp, env: {})
    out, status = Open3.capture2e(env, *args, chdir: chdir)
    raise "#{args.join(' ')}: #{out}" unless status.success?
    out
  end

  def commit(dir, message, files = {}, at:, time: "10:00:00")
    files.each do |name, body|
      FileUtils.mkdir_p(File.dirname(File.join(dir, name)))
      File.write(File.join(dir, name), body)
    end
    sh("git", "add", "-A", chdir: dir)
    env = { "GIT_AUTHOR_NAME" => "A", "GIT_AUTHOR_EMAIL" => "a@example.com", "GIT_COMMITTER_NAME" => "A",
            "GIT_COMMITTER_EMAIL" => "a@example.com", "GIT_AUTHOR_DATE" => "#{at}T#{time}Z", "GIT_COMMITTER_DATE" => "#{at}T#{time}Z" }
    sh("git", "commit", "--quiet", "--allow-empty", "-m", message, chdir: dir, env: env)
    sh("git", "rev-parse", "HEAD", chdir: dir).strip
  end

  def build_mirror
    FileUtils.mkdir_p([ root, work ])
    sh("git", "init", "--quiet", "-b", "master", work)
    shas[:old] = commit(work, "old change", { "src/backend/foo.c" => "1\n" }, at: "2024-12-01")
    sh("git", "branch", "REL_17_STABLE", chdir: work)
    shas[:before_report] = commit(work, "before the report mentions BUG #18900", { "src/backend/foo.c" => "2\n" }, at: "2025-01-01")
    shas[:fix] = commit(work, "Fix crash\n\nReported-by: x\nDiscussion: https://postgr.es/m/abc123@example.com", { "src/backend/foo.c" => "3\n" }, at: "2025-02-01")
    shas[:bug] = commit(work, "Other fix for BUG #18900", { "src/backend/bar.c" => "x\n" }, at: "2025-02-05")
    shas[:path] = commit(work, "Touch foo again", { "src/backend/foo.c" => "4\n" }, at: "2025-02-10")
    sh("git", "init", "--bare", "--quiet", "-b", "master", mirror)
    sh("git", "push", "--quiet", mirror, "master", "REL_17_STABLE", chdir: work)
  end

  def build_stable_only
    sh("git", "checkout", "--quiet", "REL_17_STABLE", chdir: work)
    shas[:stable] = commit(work, "Stable only fix for BUG #18900", { "src/backend/foo.c" => "s\n" }, at: "2025-03-01")
    sh("git", "push", "--quiet", mirror, "REL_17_STABLE", chdir: work)
    sh("git", "checkout", "--quiet", "master", chdir: work)
  end

  def write_job(messages: [], links: nil, topic: nil)
    FileUtils.mkdir_p(File.join(job, "messages"))
    File.write(File.join(job, "topic.json"), topic || JSON.generate("id" => 7, "title" => title, "first_at" => first_at))
    File.write(File.join(job, "links.json"), links || JSON.generate("linked" => [], "patch_branches" => patch_branches, "commitfest" => []))
    messages.each_with_index do |(body, message_id), i|
      header = "From: x\nDate: 2025-01-10T12:00:00Z\nMessage-ID: #{message_id || "<m#{i}@example.com>"}\nFlags: \n\n"
      File.write(File.join(job, "messages", format("%03d-%d.md", i + 1, i + 1)), "#{header}#{body}\n")
    end
  end

  def write_builds
    FileUtils.mkdir_p(File.join(root, "inst"))
    File.write(File.join(root, "inst", "builds.json"), JSON.generate(
      "refreshed_at" => "2026-12-01T00:00:00+00:00",
      "installs" => {
        "master/debug" => { "version" => "master", "flavor" => "debug", "pg_version" => "19devel", "sha" => "bbb", "state" => "ok" },
        "17/asan" => { "version" => "17", "flavor" => "asan", "pg_version" => "17.2", "sha" => "aaa", "state" => "stale" }
      }
    ))
  end

  def result
    JSON.parse(File.read(File.join(job, "candidate_commits.json")))
  end

  def branches_json = JSON.parse(File.read(File.join(job, "branches.json")))

  def build_remote(*names)
    sh("git", "init", "--quiet", "-b", "base", remote)
    commit(remote, "base", { "README" => "r\n" }, at: "2025-01-01")
    names.each { |n| sh("git", "branch", n, chdir: remote) }
  end

  def with_path(dir)
    old = ENV.fetch("PATH")
    ENV["PATH"] = "#{dir}:#{old}"
    yield
  ensure
    ENV["PATH"] = old
  end

  def fake_git(body)
    bin = File.join(tmp, "bin")
    FileUtils.mkdir_p(bin)
    real = ENV.fetch("PATH").split(":").map { |d| File.join(d, "git") }.find { |f| File.executable?(f) }
    File.write(File.join(bin, "git"), "#!/bin/sh\n#{body.gsub('REAL', real)}\n")
    File.chmod(0o755, File.join(bin, "git"))
    bin
  end

  def alive?(pid)
    Process.kill(0, pid)
    File.read("/proc/#{pid}/stat").split(") ").last.start_with?("Z") ? false : true
  rescue SystemCallError
    false
  end

  def commits = result["commits"].index_by { |c| c["sha"] }

  before do
    build_mirror
    write_builds
  end

  after { FileUtils.rm_rf(tmp) }

  describe "candidate rules" do
    before do
      write_job(messages: [ [ "see commit #{shas[:old][0, 7]} and src/backend/foo.c, ref abc123@example.com", "<abc123@example.com>" ] ])
      completer.call(paths)
    end

    it "lists a mentioned commit by its full sha with the 7 character prefix resolved" do
      entry = commits.fetch(shas[:old])
      expect(entry["sha"].size).to eq(40)
      expect(entry["why"]).to include("mentioned in thread (may be the cause, not a fix)")
      expect(entry["subject"]).to eq("old change")
      expect(entry["date"]).to eq("2024-12-01T10:00:00Z")
    end

    it "lists a commit after the report date that names a Message-ID of the thread" do
      expect(commits.fetch(shas[:fix])["why"]).to include("names a Message-ID or BUG number of the thread")
    end

    it "lists a commit after the report date that names the bug number" do
      expect(commits.fetch(shas[:bug])["why"]).to include("names a Message-ID or BUG number of the thread")
    end

    it "lists a commit after the report date that touches a path of the thread" do
      expect(commits.fetch(shas[:path])["why"]).to eq([ "touches src/backend/foo.c" ])
    end

    it "does not list a commit before the report date by path or message" do
      expect(commits).not_to have_key(shas[:before_report])
    end

    it "records since and the paths used" do
      expect(result["since"]).to eq("2025-01-10")
      expect(result["paths_used"]).to eq([ "src/backend/foo.c" ])
    end

    it "lists the heads containing the commit" do
      expect(commits.fetch(shas[:old])["branches"]).to contain_exactly("master", "REL_17_STABLE")
      expect(commits.fetch(shas[:path])["branches"]).to eq([ "master" ])
    end

    it "orders by score, then by the distance to the report date" do
      order = result["commits"].map { |c| c["sha"] }
      expect(order).to eq([ shas[:fix], shas[:bug], shas[:old], shas[:path] ])
    end
  end

  it "looks at the year after the report and ranks ties nearest to it first" do
    month = commit(work, "Path a month later", { "src/backend/baz.c" => "1\n" }, at: "2025-02-10")
    half = commit(work, "Path six months later", { "src/backend/baz.c" => "2\n" }, at: "2025-07-10")
    years = commit(work, "Path three years later", { "src/backend/baz.c" => "3\n" }, at: "2028-01-10")
    named = commit(work, "Fix BUG #18900 three years later", { "src/x.c" => "x\n" }, at: "2028-01-11")
    sh("git", "push", "--quiet", mirror, "master", chdir: work)
    write_job(messages: [ [ "src/backend/baz.c", nil ] ])
    completer.call(paths)
    order = result["commits"].map { |c| c["sha"] }
    expect(order).not_to include(years, named)
    expect(order & [ half, month ]).to eq([ month, half ])
  end

  it "sums the score over why" do
    write_job(messages: [ [ "abc123@example.com src/backend/bar.c", nil ] ])
    completer.call(paths)
    expect(result["commits"].first["sha"]).to eq(shas[:bug])
    expect(commits.fetch(shas[:bug])["why"]).to contain_exactly("names a Message-ID or BUG number of the thread", "touches src/backend/bar.c")
  end

  it "lists a commit that only a stable head contains" do
    build_stable_only
    write_job
    completer.call(paths)
    expect(commits.fetch(shas[:stable])["branches"]).to eq([ "REL_17_STABLE" ])
  end

  it "looks up an unresolvable hash and does not list it" do
    write_job(messages: [ [ "commit abcdef1234 and 1234567", nil ] ])
    calls = []
    allow(completer).to receive(:run_git).and_wrap_original { |m, *a| calls << a.first; m.call(*a) }
    expect { completer.call(paths) }.not_to raise_error
    expect(calls).to include(a_collection_including("rev-parse", "abcdef1234^{commit}"))
    expect(result["commits"].flat_map { |c| c["why"] }).not_to include(a_string_matching(/mentioned/))
  end

  it "creates no file for option-like text in a message" do
    target = File.join(tmp, "x")
    write_job(messages: [ [ "--output=#{target} --upload-pack=touch #{target} src/backend/--output=#{target}.c", "<--output=#{target}@example.com>" ] ])
    expect { completer.call(paths) }.not_to raise_error
    expect(File.exist?(target)).to be(false)
    expect(File.exist?(File.join(Dir.pwd, "--output=#{target}"))).to be(false)
  end

  it "skips a Message-ID with shell characters" do
    write_job(messages: [ [ "x", "<a$(touch #{tmp}/pwned)@example.com>" ] ])
    completer.call(paths)
    expect(File.exist?("#{tmp}/pwned")).to be(false)
    expect(commits).not_to have_key(shas[:fix])
  end

  it "drops noise subjects and commits touching too many files" do
    FileUtils.mkdir_p(work)
    noise = [ "Translation updates", "Stamp 17.3", "Update copyright for 2025" ].map do |s|
      commit(work, "#{s} BUG #18900", { "src/backend/foo.c" => "n#{s}\n" }, at: "2025-03-01")
    end
    wide = commit(work, "Big BUG #18900 sweep", (1..201).to_h { |i| [ "src/f#{i}.c", "#{i}\n" ] }, at: "2025-03-02")
    sh("git", "push", "--quiet", mirror, "master", chdir: work)
    write_job
    completer.call(paths)
    expect(commits.keys & (noise + [ wide ])).to be_empty
    expect(commits).to have_key(shas[:bug])
  end

  it "caps the list at 30 commits" do
    35.times { |i| commit(work, "Bulk BUG #18900 n#{i}", { "src/backend/n#{i}.c" => "#{i}\n" }, at: "2025-03-01") }
    sh("git", "push", "--quiet", mirror, "master", chdir: work)
    write_job
    completer.call(paths)
    expect(result["commits"].size).to eq(30)
  end

  it "cuts the subject to 200 characters" do
    commit(work, "L#{'x' * 300} BUG #18900", { "src/a.c" => "a\n" }, at: "2025-03-01")
    sh("git", "push", "--quiet", mirror, "master", chdir: work)
    write_job
    completer.call(paths)
    expect(result["commits"].map { |c| c["subject"].size }.max).to eq(200)
  end

  describe "when the report date is missing" do
    let(:first_at) { "yesterday" }

    it "skips the date rules and notes it" do
      write_job(messages: [ [ "src/backend/foo.c #{shas[:old][0, 7]}", nil ] ])
      completer.call(paths)
      expect(result["since"]).to be_nil
      expect(result["notes"]).to include(a_string_matching(/report date/))
      expect(result["commits"].map { |c| c["sha"] }).to eq([ shas[:old] ])
    end
  end

  describe "job files" do
    let(:title) { "crash in foo" }

    it "does not read a message file that is a symlink to a file outside the job dir" do
      secret = File.join(tmp, "secret.md")
      File.write(secret, "Message-ID: <abc123@example.com>\n\nsrc/backend/foo.c #{shas[:old]}\n")
      write_job
      File.symlink(secret, File.join(job, "messages", "001-1.md"))
      completer.call(paths)
      expect(result["commits"]).to be_empty
      expect(result["notes"]).to include(a_string_matching(/message files? skipped/))
    end

    it "does not read messages through a symlinked messages dir" do
      write_job
      FileUtils.rm_rf(File.join(job, "messages"))
      other = File.join(tmp, "other")
      FileUtils.mkdir_p(other)
      File.write(File.join(other, "001-1.md"), "Message-ID: <abc123@example.com>\n\nx\n")
      File.symlink(other, File.join(job, "messages"))
      completer.call(paths)
      expect(result["commits"]).to be_empty
    end

    it "does not write through a symlink at an output name" do
      write_job
      outside = File.join(tmp, "outside.json")
      File.symlink(outside, File.join(job, "candidate_commits.json"))
      completer.call(paths)
      expect(File.exist?(outside)).to be(false)
      expect(File.symlink?(File.join(job, "candidate_commits.json"))).to be(false)
    end

    it "survives invalid UTF-8 in a message" do
      write_job
      File.binwrite(File.join(job, "messages", "001-1.md"), "Message-ID: <abc123@example.com>\n\n\xff\xfe #{shas[:old][0, 8]}\n")
      expect { completer.call(paths) }.not_to raise_error
      expect(commits).to have_key(shas[:old])
    end

    it "skips an oversized message file" do
      write_job
      File.write(File.join(job, "messages", "001-1.md"), "Message-ID: <abc123@example.com>\n\n#{'a' * (10 * 1024 * 1024 + 1)}")
      completer.call(paths)
      expect(result["commits"]).to be_empty
      expect(result["notes"]).to include(a_string_matching(/message files? skipped/))
    end

    it "reads at most 200 message files" do
      write_job
      201.times { |i| File.write(File.join(job, "messages", format("%03d-%d.md", i + 1, i + 1)), "Message-ID: <m#{i}@example.com>\n\nx\n") }
      File.write(File.join(job, "messages", "300-300.md"), "Message-ID: <abc123@example.com>\n\nx\n")
      completer.call(paths)
      expect(result["commits"]).to be_empty
    end

    it "notes topic.json that is not JSON" do
      write_job(topic: "{{{")
      expect { completer.call(paths) }.not_to raise_error
      expect(result["since"]).to be_nil
      expect(result["notes"]).to include(a_string_matching(/topic\.json/))
    end

    it "gives no branches and a note for links.json that is not JSON" do
      write_job(links: "not json")
      expect { completer.call(paths) }.not_to raise_error
      expect(branches_json).to eq("branches" => [], "notes" => [ "links.json is not valid JSON" ])
    end

    it "notes links.json with a wrong shape" do
      write_job(links: JSON.generate("patch_branches" => "a"))
      completer.call(paths)
      expect(branches_json).to eq("branches" => [], "notes" => [ "links.json has no patch_branches list" ])
    end
  end

  describe "patch branches" do
    let(:patch_branches) do
      [ "good/branch", "missing", "--upload-pack=touch #{tmp}/pwned", "-x", "a..b", "a b", "ok.name_1" ]
    end

    before do
      sh("git", "init", "--quiet", "-b", "base", remote)
      commit(remote, "base", { "README" => "r\n" }, at: "2025-01-01")
      sh("git", "branch", "good/branch", chdir: remote)
      sh("git", "checkout", "--quiet", "good/branch", chdir: remote)
      commit(remote, "patch work", { "src/p.c" => "p\n" }, at: "2025-01-05")
      sh("git", "branch", "ok.name_1", chdir: remote)
      write_job
      completer.call(paths)
    end

    def entries = branches_json["branches"].index_by { |b| b["name"] }

    it "fetches a good branch into branches.git" do
      expect(entries.fetch("good/branch")).to include("fetched" => true)
      expect(sh("git", "--git-dir=#{job}/branches.git", "log", "-1", "--format=%s", "good/branch").strip).to eq("patch work")
      expect(sh("git", "--git-dir=#{job}/branches.git", "log", "-1", "--format=%s", "ok.name_1").strip).to eq("patch work")
    end

    it "records a missing branch as not fetched with the first error line" do
      entry = entries.fetch("missing")
      expect(entry["fetched"]).to be(false)
      expect(entry["error"]).to be_a(String).and satisfy { |e| e.size <= 200 && !e.include?("\n") }
    end

    it "skips and records bad names" do
      [ "--upload-pack=touch #{tmp}/pwned", "-x", "a..b", "a b" ].each do |name|
        expect(entries.fetch(name)).to include("fetched" => false, "error" => a_string_matching(/invalid/))
      end
      expect(File.exist?("#{tmp}/pwned")).to be(false)
    end

    it "points alternates at the mirror objects" do
      expect(File.read(File.join(job, "branches.git", "objects", "info", "alternates")).lines.map(&:strip)).to eq([ "#{mirror}/objects" ])
    end

    it "transfers only the patch commits" do
      count = sh("git", "--git-dir=#{job}/branches.git", "count-objects", "-v")[/^in-pack: (\d+)/, 1].to_i
      loose = sh("git", "--git-dir=#{job}/branches.git", "count-objects", "-v")[/^count: (\d+)/, 1].to_i
      expect(count + loose).to be < 10
    end
  end

  it "uses at most 10 branch names" do
    sh("git", "init", "--quiet", "-b", "base", remote)
    commit(remote, "base", { "README" => "r\n" }, at: "2025-01-01")
    names = (1..12).map { |i| "b#{i}" }
    names.each { |n| sh("git", "branch", n, chdir: remote) }
    write_job(links: JSON.generate("patch_branches" => names))
    completer.call(paths)
    expect(branches_json["branches"].size).to eq(10)
  end

  describe "env files" do
    before do
      write_job
      completer.call(paths)
    end

    it "writes env.json with sorted installs and the limits" do
      env = JSON.parse(File.read(paths.env_file))
      expect(env).to eq(
        "topic_id" => "7", "run_id" => "r-1",
        "installs" => [
          { "target" => "17/asan", "version" => "17", "sha" => "aaa", "state" => "stale" },
          { "target" => "master/debug", "version" => "master", "sha" => "bbb", "state" => "ok" }
        ],
        "limits" => config.limits
      )
    end

    it "writes env.verify.json with the verify limits" do
      env = JSON.parse(File.read(paths.verify_env_file))
      expect(env["limits"]).to eq(config.verify_limits)
      expect(env["installs"].size).to eq(2)
    end

    it "writes the env files world readable" do
      expect(File.stat(paths.env_file).mode & 0o777).to eq(0o644)
      expect(File.stat(paths.verify_env_file).mode & 0o777).to eq(0o644)
    end
  end

  describe "errors" do
    it "raises without a mirror" do
      FileUtils.rm_rf(mirror)
      write_job
      expect { completer.call(paths) }.to raise_error(described_class::Error, /mirror/)
    end

    it "raises without builds.json" do
      FileUtils.rm_f(File.join(root, "inst", "builds.json"))
      write_job
      expect { completer.call(paths) }.to raise_error(described_class::Error, /builds/)
    end

    it "raises with a broken builds.json" do
      File.write(File.join(root, "inst", "builds.json"), "nope")
      write_job
      expect { completer.call(paths) }.to raise_error(described_class::Error, /builds/)
    end
  end

  describe "the time limit" do
    let(:completer) { described_class.new(root: root, config: config, git_timeout: 0.3) }

    it "reports a hanging git as a failed step and kills its children" do
      pidfile = File.join(tmp, "pid")
      bin = fake_git("sleep 60 &\necho $! > #{pidfile}\nsleep 30")
      write_job(messages: [ [ "src/backend/foo.c", nil ] ])
      started = Time.now
      with_path(bin) { expect { completer.call(paths) }.not_to raise_error }
      expect(Time.now - started).to be < 15
      expect(result["commits"]).to eq([])
      expect(result["notes"]).to include(a_string_matching(/timed out/))
      pid = File.read(pidfile).to_i
      sleep 0.2
      expect(alive?(pid)).to be(false)
    end
  end

  describe "fetch budget" do
    let(:patch_branches) { %w[a b c] }
    let(:fetch_log) { File.join(tmp, "fetches") }

    before { build_remote(*patch_branches) }

    it "does not try the rest after a fetch timed out" do
      bin = fake_git("case \" $* \" in *\" fetch \"*) echo x >> #{fetch_log}; sleep 30;; *) exec REAL \"$@\";; esac")
      write_job
      c = described_class.new(root: root, config: config, git_timeout: 0.3)
      with_path(bin) { c.call(paths) }
      expect(File.readlines(fetch_log).size).to eq(1)
      expect(branches_json["branches"].map { |b| b["error"] }).to match([ /timed out/, "skipped after a timeout", "skipped after a timeout" ])
      expect(branches_json["branches"].map { |b| b["fetched"] }).to eq([ false, false, false ])
    end

    it "caps a fetch at what is left of the total budget and skips the rest" do
      bin = fake_git("case \" $* \" in *\" fetch \"*) echo x >> #{fetch_log}; sleep 30;; *) exec REAL \"$@\";; esac")
      write_job
      c = described_class.new(root: root, config: config, git_timeout: 5, fetch_budget: 0.3)
      started = Time.now
      with_path(bin) { c.call(paths) }
      expect(Time.now - started).to be < 3
      expect(File.readlines(fetch_log).size).to eq(1)
      expect(branches_json["branches"].map { |b| b["fetched"] }).to eq([ false, false, false ])
    end

    it "does not fetch at all without budget" do
      write_job
      c = described_class.new(root: root, config: config, fetch_budget: 0)
      c.call(paths)
      expect(branches_json["branches"].map { |b| b["error"] }).to all(eq("skipped, fetch time budget used up"))
    end
  end

  describe "branches.git in the job dir" do
    let(:patch_branches) { [ "good/branch" ] }
    let(:marker) { File.join(tmp, "marker") }
    let(:outside) { File.join(tmp, "outside") }

    before do
      build_remote("good/branch")
      write_job
      repo = File.join(job, "branches.git")
      sh("git", "init", "--bare", "--quiet", repo)
      hook = "#!/bin/sh\ntouch #{marker}\n"
      FileUtils.mkdir_p(File.join(repo, "hooks"))
      File.write(File.join(repo, "hooks", "reference-transaction"), hook)
      File.chmod(0o755, File.join(repo, "hooks", "reference-transaction"))
      other = File.join(tmp, "hooks2")
      FileUtils.mkdir_p(other)
      File.write(File.join(other, "reference-transaction"), hook)
      File.chmod(0o755, File.join(other, "reference-transaction"))
      File.write(File.join(repo, "config"), "[core]\n\tbare = true\n\thooksPath = #{other}\n")
      FileUtils.mkdir_p(outside)
      FileUtils.rm_rf(File.join(repo, "objects"))
      File.symlink(outside, File.join(repo, "objects"))
    end

    it "starts from a clean repository: no hook runs, nothing is written outside" do
      completer.call(paths)
      expect(branches_json["branches"]).to eq([ { "name" => "good/branch", "fetched" => true, "error" => nil } ])
      expect(File.exist?(marker)).to be(false)
      expect(Dir.children(outside)).to be_empty
      expect(File.symlink?(File.join(job, "branches.git", "objects"))).to be(false)
    end
  end

  describe "git isolation" do
    let(:patch_branches) { [ "good/branch" ] }

    it "ignores the global git config of the host user" do
      build_remote("good/branch")
      write_job
      global = File.join(tmp, "gitconfig")
      File.write(global, "[url \"#{tmp}/nowhere\"]\n\tinsteadOf = #{remote}\n")
      ENV["GIT_CONFIG_GLOBAL"] = global
      completer.call(paths)
      expect(branches_json["branches"].first["fetched"]).to be(true)
    end
  end

  describe "output files" do
    it "replaces a symlink and a hard link at the output names" do
      write_job
      outside = File.join(tmp, "outside.json")
      linked = File.join(tmp, "linked.json")
      File.write(outside, "keep")
      File.write(linked, "keep")
      File.symlink(outside, File.join(job, "candidate_commits.json"))
      File.link(linked, File.join(job, "branches.json"))
      completer.call(paths)
      expect(File.read(outside)).to eq("keep")
      expect(File.read(linked)).to eq("keep")
      %w[candidate_commits.json branches.json].each do |name|
        expect(File.lstat(File.join(job, name))).to be_file
        expect(File.lstat(File.join(job, name)).nlink).to eq(1)
      end
      expect(JSON.parse(File.read(File.join(job, "candidate_commits.json")))).to include("commits")
    end
  end

  describe "one instance for many jobs" do
    it "does not carry state between calls" do
      write_job(messages: [ [ "src/backend/foo.c", nil ] ])
      completer.call(paths)
      second = Triage::Processor::Paths.new(root: root, topic_id: 8, run_id: "r-2").create!
      FileUtils.cp_r("#{job}/.", second.job_dir)
      allow(completer).to receive(:list_heads).and_raise("boom")
      completer.call(second)
      data = JSON.parse(File.read(File.join(second.job_dir, "candidate_commits.json")))
      expect(data["commits"]).to eq([])
      expect(data["notes"]).to include("candidates failed: boom")
      expect(JSON.parse(File.read(File.join(second.job_dir, "branches.json")))["notes"]).to eq([])
    end
  end

  describe "builds.json of the wrong shape" do
    [ "[]", "5", "null", '{"installs": []}', '{"installs": 3}', '{"installs": {"a": 1}}', '{"installs": {"a": null}}' ].each do |text|
      it "raises Error for #{text}" do
        File.write(File.join(root, "inst", "builds.json"), text)
        write_job
        expect { completer.call(paths) }.to raise_error(described_class::Error, /builds/)
      end
    end
  end

  describe "report day" do
    [ "Asia/Tokyo", "America/Los_Angeles" ].each do |zone|
      it "lists commits from early on the report day in #{zone}" do
        shas[:same_id] = commit(work, "Same day abc123@example.com", { "src/other.c" => "o\n" }, at: "2025-01-10", time: "00:30:00")
        shas[:same_path] = commit(work, "Same day path", { "src/backend/foo.c" => "d\n" }, at: "2025-01-10", time: "00:30:00")
        sh("git", "push", "--quiet", mirror, "master", chdir: work)
        write_job(messages: [ [ "src/backend/foo.c", "<abc123@example.com>" ] ])
        old = ENV["TZ"]
        ENV["TZ"] = zone
        begin
          completer.call(paths)
        ensure
          ENV["TZ"] = old
        end
        expect(commits.fetch(shas[:same_id])["why"]).to include("names a Message-ID or BUG number of the thread")
        expect(commits.fetch(shas[:same_path])["why"]).to include("touches src/backend/foo.c")
      end
    end
  end

  describe "reference rules" do
    it "does not use a Message-ID without exactly one @ or with an empty side" do
      commit(work, "postgres_fdw: tweak", { "src/zz.c" => "z\n" }, at: "2025-03-01")
      sh("git", "push", "--quiet", mirror, "master", chdir: work)
      write_job(messages: [ [ "x", "<postgres_fdw>" ], [ "x", "<@postgres_fdw>" ], [ "x", "<postgres_fdw@>" ], [ "x", "<a@b@postgres_fdw>" ] ])
      completer.call(paths)
      expect(commits.select { |_, c| c["why"].grep(/Message-ID/).any? }.keys).to eq([ shas[:bug] ])
      expect(commits.values.map { |c| c["subject"] }).not_to include("postgres_fdw: tweak")
    end

    it "takes the bug number only from the title and only with 3 to 7 digits" do
      long = commit(work, "Mentions BUG #189001234", { "src/q.c" => "q\n" }, at: "2025-03-01")
      body = commit(work, "Fix for BUG #55555", { "src/r.c" => "r\n" }, at: "2025-03-02")
      sh("git", "push", "--quiet", mirror, "master", chdir: work)
      write_job(messages: [ [ "see BUG #55555", nil ] ])
      completer.call(paths)
      expect(commits.keys).not_to include(long, body)
    end

    it "ignores a two digit bug number in the title" do
      two = commit(work, "Fix BUG #12", { "src/q.c" => "q\n" }, at: "2025-03-01")
      sh("git", "push", "--quiet", mirror, "master", chdir: work)
      write_job(topic: JSON.generate("title" => "BUG #12: x", "first_at" => first_at))
      completer.call(paths)
      expect(commits.keys).not_to include(two)
    end
  end

  describe "scan caps" do
    it "stops scanning a huge message and keeps the lookups bounded" do
      write_job(messages: [ [ "abcdef1 " * 650_000, nil ] ])
      calls = []
      allow(completer).to receive(:run_git).and_wrap_original { |m, *a| calls << a.first; m.call(*a) }
      started = Time.now
      completer.call(paths)
      expect(Time.now - started).to be < 2
      expect(calls.count { |a| a.include?("rev-parse") }).to be <= 40
    end

    it "looks at no more than the token cap" do
      text = (1..100_000).map { |i| format("%07xa", i + 0x1000000) }.join(" ")
      looked = 0
      pools = completer.send(:collect, [ text ], described_class::HASH_SCAN, many: 1_000_000) { |_| looked += 1; :many }
      expect(looked).to eq(described_class::TOKEN_CAP)
      expect(pools[:many].size).to eq(described_class::TOKEN_CAP)
    end

    it "resolves at most 40 distinct hashes" do
      text = (1..5000).map { |i| format("%07xa", i + 0x1000000) }.join(" ")
      write_job(messages: [ [ text, nil ] ])
      calls = []
      allow(completer).to receive(:run_git).and_wrap_original { |m, *a| calls << a.first; m.call(*a) }
      completer.call(paths)
      expect(calls.count { |a| a.include?("rev-parse") }).to eq(40)
    end

    it "finds a real sha after many digit-only numbers" do
      numbers = (1..500).map { |i| format("%07d", 1_000_000 + i) }.join(" ")
      write_job(messages: [ [ "#{numbers} #{shas[:old][0, 10]}", nil ] ])
      completer.call(paths)
      expect(commits.fetch(shas[:old])["why"]).to include("mentioned in thread (may be the cause, not a fix)")
    end
  end

  describe "git arguments" do
    let(:patch_branches) { [ "good/branch" ] }

    it "passes hooksPath and fsckObjects to the fetch and hooksPath to the init" do
      build_remote("good/branch")
      write_job
      calls = []
      allow(completer).to receive(:run_git).and_wrap_original { |m, *a| calls << a.first; m.call(*a) }
      completer.call(paths)
      fetch = calls.find { |a| a.include?("fetch") }
      init = calls.find { |a| a.include?("init") }
      expect(fetch.each_cons(2)).to include([ "-c", "core.hooksPath=/dev/null" ], [ "-c", "fetch.fsckObjects=true" ])
      expect(init.each_cons(2)).to include([ "-c", "core.hooksPath=/dev/null" ])
    end
  end

  describe "a branches.git that can not be cleared" do
    let(:patch_branches) { [ "good/branch" ] }
    let(:marker) { File.join(tmp, "marker") }

    it "runs no hook and either fetches into a clean repository or skips with a note" do
      build_remote("good/branch")
      write_job
      hooks = File.join(job, "branches.git", "hooks")
      FileUtils.mkdir_p(hooks)
      File.write(File.join(hooks, "reference-transaction"), "#!/bin/sh\ntouch #{marker}\n")
      File.chmod(0o755, File.join(hooks, "reference-transaction"))
      File.chmod(0o555, hooks)
      begin
        completer.call(paths)
      ensure
        File.chmod(0o755, hooks) if File.directory?(hooks)
      end
      expect(File.exist?(marker)).to be(false)
      data = branches_json
      if Process.uid != 0
        expect(data["notes"]).to eq([ "branches skipped: could not clear branches.git" ])
      end
      if data["notes"].empty?
        expect(data["branches"].first["fetched"]).to be(true)
      else
        expect(data["notes"]).to eq([ "branches skipped: could not clear branches.git" ])
        expect(data["branches"]).to eq([ { "name" => "good/branch", "fetched" => false, "error" => "could not clear branches.git" } ])
      end
    end
  end

  describe "file modes" do
    it "writes the env files world readable under a strict umask" do
      write_job
      old = File.umask(0o077)
      begin
        completer.call(paths)
      ensure
        File.umask(old)
      end
      expect(File.stat(paths.env_file).mode & 0o777).to eq(0o644)
      expect(File.stat(paths.verify_env_file).mode & 0o777).to eq(0o644)
    end
  end
end
