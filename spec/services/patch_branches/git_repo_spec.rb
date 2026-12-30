require "rails_helper"

RSpec.describe PatchBranches::GitRepo do
  around do |example|
    Dir.mktmpdir { |dir| @dir = dir; example.run }
  end

  let(:fixture) { GitFixtureRepo.new(@dir) }
  let(:repo) { described_class.new(fixture.path) }

  it "leaves invalid UTF-8 alone with raw" do
    invalid = (+"a\xC3(b").force_encoding(Encoding::BINARY)
    File.binwrite(File.join(@dir, "bin.dat"), invalid)
    sha = repo.run!("hash-object", "-w", "--", "bin.dat").stdout.strip

    raw = repo.run("cat-file", "blob", sha, raw: true)
    expect(raw.stdout.encoding).to eq(Encoding::BINARY)
    expect(raw.stdout).to eq(invalid)
    expect(repo.run("cat-file", "blob", sha).stdout.bytes).not_to eq(invalid.bytes)
  end

  it "reports failures without raising, and run! raises with the output" do
    result = repo.run("rev-parse", "--verify", "nope")
    expect(result).not_to be_success
    expect(result.output).not_to be_empty
    expect { repo.run!("rev-parse", "--verify", "nope") }
      .to raise_error(PatchBranches::GitRepo::Error, /nope/)
  end

  it "rev_parse resolves refs to shas" do
    sha = fixture.commit(subject: "first")
    expect(repo.rev_parse("master")).to eq(sha)
    expect(repo.rev_parse("garbage")).to be_nil
  end

  it "blob_sha resolves commit:path" do
    fixture.commit(subject: "first", files: { "a.c" => "hello\n" })
    sha = repo.rev_parse("master")
    expect(repo.blob_sha(sha, "a.c")).to match(/\A[0-9a-f]{40}\z/)
    expect(repo.blob_sha(sha, "missing.c")).to be_nil
  end

  it "blob_shas resolves many paths in one call" do
    fixture.commit(subject: "first", files: { "a.c" => "hello\n", "sub dir/b file.c" => "world\n" })
    sha = repo.rev_parse("master")
    blobs = repo.blob_shas(sha, [ "a.c", "sub dir/b file.c", "missing.c" ])
    expect(blobs.keys).to contain_exactly("a.c", "sub dir/b file.c")
    expect(blobs["a.c"]).to eq(repo.blob_sha(sha, "a.c"))
    expect(blobs["sub dir/b file.c"]).to eq(repo.blob_sha(sha, "sub dir/b file.c"))
    expect(repo.blob_shas("0" * 40, [ "a.c" ])).to eq({})
  end

  describe "commit metadata" do
    it "commit_time and commit_height for a valid sha, nil otherwise" do
      date = "2026-03-04T05:06:07+00:00"
      first = fixture.commit(subject: "first", date: date)
      fixture.commit(subject: "second")
      sha = repo.rev_parse("HEAD")
      expect(repo.commit_time(first)).to eq(Time.zone.parse(date))
      expect(repo.commit_height(first)).to eq(1)
      expect(repo.commit_height(sha)).to eq(2)
      expect(repo.commit_time("0" * 40)).to be_nil
      expect(repo.commit_height("0" * 40)).to be_nil
    end
  end

  describe "timeouts, process groups, and budgets" do
    before { fixture.commit(subject: "first", files: { "a.c" => "hello\n" }) }

    it "kills a timed-out command and its child process group with TERM then KILL" do
      pid_file = File.join(@dir, "child.pid")
      # alias that ignores SIGTERM and spawns a background sleeper in the same pgroup
      script = "trap '' TERM; sleep 30 & echo $! > #{pid_file}; wait"
      stub_const("#{described_class}::TERM_GRACE", 0.2)
      killed_calls = []
      tracked = described_class.new(fixture.path, on_kill: ->(r, res) { killed_calls << [ r, res ] })

      result = tracked.run("-c", "alias.hang=!sh -c #{Shellwords.escape(script)}", "hang", timeout: 0.2)

      expect(result).not_to be_success
      expect(result).to be_timed_out
      expect(result).to be_killed
      expect(result.output).to include("timed out")
      expect(killed_calls.size).to eq(1)

      child_pid = File.read(pid_file).to_i
      expect(child_pid).to be > 0
      # give OS a moment to finalize group kill
      sleep 0.05
      expect { Process.kill(0, child_pid) }.to raise_error(Errno::ESRCH)
    end

    it "terminates a grandchild holding stdout open after the parent exits" do
      pid_file = File.join(@dir, "orphan.pid")
      script = "sleep 30 & echo $! > #{pid_file}; exit 0"
      stub_const("#{described_class}::DRAIN_GRACE", 0.2)
      stub_const("#{described_class}::TERM_GRACE", 0.2)

      result = repo.run("-c", "alias.leak=!sh -c #{Shellwords.escape(script)}", "leak", timeout: 5)

      expect(result).to be_timed_out
      expect(result).not_to be_success
      orphan_pid = File.read(pid_file).to_i
      sleep 0.05
      expect { Process.kill(0, orphan_pid) }.to raise_error(Errno::ESRCH)
    end

    it "raises TimeoutError from run! and query helpers on timeout" do
      timeout_result = described_class::Result.new("", "timed out", nil, true, nil)
      allow(repo).to receive(:run).and_return(timeout_result)

      expect { repo.run!("status") }.to raise_error(described_class::TimeoutError)
      expect { repo.rev_parse("HEAD") }.to raise_error(described_class::TimeoutError)
      expect { repo.blob_sha("HEAD", "a.c") }.to raise_error(described_class::TimeoutError)
      expect { repo.blob_shas("HEAD", [ "a.c" ]) }.to raise_error(described_class::TimeoutError)
      expect { repo.upstream_commit?("a" * 40) }.to raise_error(described_class::TimeoutError)
      expect { repo.commit_time("a" * 40) }.to raise_error(described_class::TimeoutError)
      expect { repo.commit_height("a" * 40) }.to raise_error(described_class::TimeoutError)
      expect { repo.healthy_worktree? }.to raise_error(described_class::TimeoutError)
    end

    it "caps commands to the active deadline and lets independent budget override it" do
      described_class.with_deadline(-1) do
        expect(repo.run("rev-parse", "HEAD")).to be_timed_out
        described_class.with_independent_budget(10) do
          expect(repo.run("rev-parse", "HEAD")).to be_success
        end
      end
    end
  end
end
