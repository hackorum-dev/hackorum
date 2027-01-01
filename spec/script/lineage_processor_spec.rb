require "rails_helper"
require "open3"
require "tmpdir"

RSpec.describe "script/lineage_processor.rb" do
  let(:script) { Rails.root.join("script/lineage_processor.rb").to_s }
  # CI turns on eager load, which doubles the boot of each run: one example keeps it
  let(:env) { { "LINEAGE_SERVER" => nil, "LINEAGE_API_TOKEN" => nil, "TRIAGE_RUNNER" => nil, "CI" => nil } }

  def run(*args, env: self.env)
    Open3.capture3(env, RbConfig.ruby, script, "--server", "http://127.0.0.1:9", "--token", "t", "--limit", "0", *args)
  end

  it "refuses triage options without --work triage" do
    out, err, status = run("--runner", "claude")
    expect(status.exitstatus).to eq(1)
    expect(err).to include("--runner only with --work triage")
    expect(out).to be_empty
  end

  %w[lineage classify].each do |kind|
    describe "--work #{kind}" do
      around { |ex| Dir.mktmpdir { |dir| @root = File.realpath(dir); ex.run } }

      let(:env) { super().merge("TRIAGE_ROOT" => nil, "ENGINE" => "/no/podman") }

      it "needs a root and stops before the first claim when something is missing" do
        _, err, status = run("--work", kind)
        expect([ status.exitstatus, err ]).to match([ 1, /no triage root: --root or TRIAGE_ROOT/ ])
        _, err, status = run("--work", kind, env: env.merge("TRIAGE_ROOT" => @root))
        expect([ status.exitstatus, err ]).to match([ 1, %r{/no/podman does not run} ])
      end

      it "needs no root for --stats" do
        _, err, status = run("--work", kind, "--stats")
        expect([ status.exitstatus, err ]).to match([ 1, /server error/ ])
      end

      it "--clean removes its own uploaded runs only" do
        own, left, other = [ [ kind, 1 ], [ kind, 2 ], [ "other", 1 ] ].map do |dir, id|
          Triage::Processor::Paths.new(root: File.join(@root, dir), topic_id: 7, run_id: id).create!
        end
        [ own, other ].each { |paths| FileUtils.touch(File.join(paths.ctl_dir, "uploaded")) }
        out, err, status = run("--work", kind, "--clean", "--root", @root)
        expect(status.success?).to be(true), err
        expect(out).to eq("removed 1 run(s)\n")
        expect([ own, left, other ].map { |paths| File.exist?(paths.job_dir) }).to eq([ false, true, true ])
      end
    end
  end

  it "has no options for another checkout or job dir" do
    %w[--repo --jobs-root].each do |option|
      _, err, status = run(option, "/x")
      expect(status.success?).to be(false)
      expect(err).to include("invalid option: #{option}")
    end
  end

  describe "--work triage" do
    describe "--runner" do
      around do |ex|
        Dir.mktmpdir("built") do |root|
          @root = root
          FileUtils.mkdir_p([ File.join(root, "repo.git"), File.join(root, "inst") ])
          File.write(File.join(root, "inst", "builds.json"), "{}")
          ex.run
        end
      end

      it "refuses to start while the box lock is held" do
        File.open(File.join(@root, "lock"), File::RDWR | File::CREAT) do |f|
          f.flock(File::LOCK_EX)
          _, err, status = run("--work", "triage", "--root", @root)
          expect(status.exitstatus).to eq(1)
          expect(err).to include("a job or a refresh is running")
          expect(err).not_to include("login")
        end
      end

      it "takes the runner from TRIAGE_RUNNER, --runner first, eager loaded" do
        claude_env = env.merge("TRIAGE_RUNNER" => "claude", "CI" => "1")
        _, err, status = run("--work", "triage", "--root", @root, env: claude_env)
        expect(status.exitstatus).to eq(1)
        expect(err).to include("claude login .credentials.json is missing, run: task triage-login")

        _, err, status = run("--work", "triage", "--root", @root, "--runner", "codex", env: claude_env)
        expect(status.exitstatus).to eq(1)
        expect(err).to include("codex login auth.json is missing, run: task triage-login")
      end
    end

    describe "cleaning" do
      let(:root) { File.realpath(Dir.mktmpdir("clean")) }
      let(:runs) do
        %w[1 2 3 local-1].to_h { |id| [ id, Triage::Processor::Paths.new(root:, topic_id: 7, run_id: id).create! ] }
      end
      let(:orphan) { Triage::Processor::Paths.new(root:, topic_id: 8, run_id: 4) }
      let(:quota_dir) { File.join(root, "ctl", "quota") }

      before do
        FileUtils.touch(File.join(runs["1"].job_dir, "uploaded"))
        FileUtils.touch(runs["3"].parked)
        FileUtils.mkdir_p([ orphan.ctl_dir, File.join(quota_dir, "proxy") ])
        File.write(File.join(quota_dir, "usage.json"), "{}")
      end

      after { FileUtils.rm_rf(root) }

      def triage(*args) = Open3.capture3(env, RbConfig.ruby, script, "--work", "triage", "--root", root, *args)

      def present?(paths) = [ paths.job_dir, paths.ctl_dir ].map { |d| File.directory?(d) }

      it "--clean removes every queue run that is not parked, without the server options" do
        out, err, status = triage("--clean")
        expect(status.success?).to be(true), err
        expect(out).to include("removed 3 run(s), left 1 parked")
        expect(present?(runs["1"])).to eq([ false, false ])
        expect(present?(runs["2"])).to eq([ false, false ])
        expect(File.exist?(orphan.ctl_dir)).to be(false)
        expect(present?(runs["3"])).to eq([ true, true ])
        expect(present?(runs["local-1"])).to eq([ true, true ])
        expect(File.file?(File.join(quota_dir, "usage.json"))).to be(true)
      end

      it "--drop-parked removes the parked jobs only" do
        out, err, status = triage("--drop-parked")
        expect(status.success?).to be(true), err
        expect(out).to include("dropped 1 parked job(s)")
        expect(present?(runs["3"])).to eq([ false, false ])
        %w[1 2 local-1].each { |id| expect(present?(runs[id])).to eq([ true, true ]) }
        expect(File.directory?(orphan.ctl_dir)).to be(true)
      end

      it "--clean refuses while the box lock is held" do
        File.open(File.join(root, "lock"), File::RDWR | File::CREAT, 0o644) do |lock|
          lock.flock(File::LOCK_EX)
          _, err, status = triage("--clean")
          expect(status.success?).to be(false)
          expect(err).to include("a job or a refresh is running")
        end
        %w[1 2 3 local-1].each { |id| expect(present?(runs[id])).to eq([ true, true ]) }
      end
    end
  end
end
