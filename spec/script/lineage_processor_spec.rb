require "rails_helper"
require "open3"
require "tmpdir"

RSpec.describe "script/lineage_processor.rb" do
  let(:script) { Rails.root.join("script/lineage_processor.rb").to_s }
  let(:env) { { "LINEAGE_SERVER" => nil, "LINEAGE_API_TOKEN" => nil, "TRIAGE_RUNNER" => nil } }

  def run(*args, env: self.env)
    Open3.capture3(env, RbConfig.ruby, script, "--server", "http://127.0.0.1:9", "--token", "t", "--limit", "0", *args)
  end

  it "runs classify without --model and --effort" do
    _, err, = run("--work", "classify")
    expect(err).not_to include("--model")
  end

  [ %w[--drop-parked], %w[--on-limit wait], %w[--root /tmp/nowhere], %w[--runner agy] ].each do |args|
    it "refuses #{args.first} without --work triage" do
      out, err, status = run(*args)
      expect(status.exitstatus).to eq(1)
      expect(err).to include("#{args.first} only with --work triage")
      expect(out).to be_empty
    end
  end

  describe "--work triage" do
    it "refuses a concurrency below 1" do
      Dir.mktmpdir("unbuilt") do |root|
        _, err, status = run("--work", "triage", "--root", root, "--concurrency", "0")
        expect(status.success?).to be(false)
        expect(err).to match(/concurrency/)
      end
    end

    it "refuses an unknown phase" do
      _, err, status = run("--work", "triage", "--phase", "nosuch")
      expect(status.success?).to be(false)
      expect(err).to include("invalid phase: nosuch (valid: requeue, first)")
    end

    it "refuses a root without the built box before anything else" do
      Dir.mktmpdir("unbuilt") do |root|
        _, err, status = run("--work", "triage", "--root", root)
        expect(status.exitstatus).to eq(1)
        expect(err).to include("the triage box is not built: run task triage-refresh")
      end
    end

    it "refuses an unknown --on-limit" do
      _, err, status = run("--work", "triage", "--on-limit", "nosuch")
      expect(status.success?).to be(false)
      expect(err).to include("invalid argument: --on-limit nosuch")
    end

    describe "--runner" do
      around do |ex|
        Dir.mktmpdir("built") do |root|
          @root = root
          FileUtils.mkdir_p([ File.join(root, "repo.git"), File.join(root, "inst") ])
          File.write(File.join(root, "inst", "builds.json"), "{}")
          ex.run
        end
      end

      it "refuses a concurrency above 1 with agy" do
        _, err, status = run("--work", "triage", "--root", @root, "--runner", "agy", "--concurrency", "2")
        expect(status.success?).to be(false)
        expect(err).to include("agy runs one job at a time")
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

      it "refuses an unknown runner" do
        _, err, status = run("--work", "triage", "--root", @root, "--runner", "nosuch")
        expect(status.exitstatus).to eq(1)
        expect(err).to include('invalid value for runner: "nosuch"')
      end

      it "checks the login of the configured runner, or the one it names" do
        _, err, status = run("--work", "triage", "--root", @root)
        expect(status.exitstatus).to eq(1)
        expect(err).to include("codex login auth.json is missing, run: task triage-login")

        _, err, status = run("--work", "triage", "--root", @root, "--runner", "agy")
        expect(status.exitstatus).to eq(1)
        expect(err).to include("agy login token is missing, run: task triage-login")

        _, err, status = run("--work", "triage", "--root", @root, "--runner", "claude")
        expect(status.exitstatus).to eq(1)
        expect(err).to include("claude login .credentials.json is missing, run: task triage-login")
      end

      it "says why the codex config could not be written, without a backtrace" do
        home = File.join(@root, "codex-home")
        FileUtils.mkdir_p(File.join(home, "config.toml"))
        File.write(File.join(home, "auth.json"), JSON.generate(tokens: { access_token: "a" * 30 }))

        out, err, status = run("--work", "triage", "--root", @root)

        expect(status.exitstatus).to eq(1)
        expect(err).to include("Is a directory")
        expect(err).not_to include("Errno::", "lineage_processor.rb:")
        expect(out).to be_empty
      end

      it "takes the runner from TRIAGE_RUNNER, --runner first" do
        agy_env = env.merge("TRIAGE_RUNNER" => "agy")
        _, err, status = run("--work", "triage", "--root", @root, env: agy_env)
        expect(status.exitstatus).to eq(1)
        expect(err).to include("agy login token is missing, run: task triage-login")

        _, err, status = run("--work", "triage", "--root", @root, "--runner", "codex", env: agy_env)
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

      %w[--clean --drop-parked].each do |flag|
        it "#{flag} refuses while the box lock is held" do
          File.open(File.join(root, "lock"), File::RDWR | File::CREAT, 0o644) do |lock|
            lock.flock(File::LOCK_EX)
            _, err, status = triage(flag)
            expect(status.success?).to be(false)
            expect(err).to include("a job or a refresh is running")
          end
          %w[1 2 3 local-1].each { |id| expect(present?(runs[id])).to eq([ true, true ]) }
        end
      end
    end
  end
end
