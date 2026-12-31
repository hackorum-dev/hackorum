require "rails_helper"
require "tmpdir"

RSpec.describe Triage::Box, :triage_user do
  def sh(*cmd)
    out = IO.popen(cmd, err: [ :child, :out ], &:read)
    raise out unless $?.success?
  end

  def upstream_in(dir)
    path = "#{dir}/up"
    sh("git", "init", "-q", path)
    sh("git", "-C", path, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x")
    path
  end

  let(:spawned) { [] }
  let(:spawn) { ->(argv) { spawned << argv; 0 } }

  describe ".refresh!" do
    it "refuses with a parked job, touching nothing" do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p("#{root}/jobs/1/2")
        FileUtils.touch("#{root}/jobs/1/2/parked")
        expect { described_class.refresh!(%w[--only master], spawn:, root:) }.to raise_error(Triage::Box::Parked, /#{root}\/jobs\/1\/2/)
        expect(spawned).to be_empty
        expect(File.exist?("#{root}/repo.git")).to be(false)
      end
    end

    it "rechecks parked jobs once the lock is held" do
      Dir.mktmpdir do |tmp|
        root = "#{tmp}/root"
        FileUtils.mkdir_p("#{root}/jobs/1/2")
        allow(Triage::Box::Lock).to receive(:hold).and_wrap_original do |orig, r, &blk|
          orig.call(r) do
            FileUtils.touch("#{root}/jobs/1/2/parked")
            blk.call
          end
        end
        expect { described_class.refresh!([], spawn:, root:, upstream: "#{tmp}/nope") }.to raise_error(Triage::Box::Parked)
        expect(spawned).to be_empty
        expect(File.exist?("#{root}/repo.git")).to be(false)
      end
    end

    it "raises Busy while the lock is held" do
      Dir.mktmpdir do |root|
        Triage::Box::Lock.hold(root) do
          expect { described_class.refresh!([], spawn:, root:) }.to raise_error(Triage::Box::Lock::Busy)
        end
        expect(spawned).to be_empty
      end
    end

    it "clones, lays out the root, spawns, then fetches next time" do
      Dir.mktmpdir do |tmp|
        root = "#{tmp}/root"
        up = upstream_in(tmp)
        status = nil
        expect { status = described_class.refresh!(%w[--only master], spawn:, root:, upstream: up) }
          .to output("cloning #{up} into #{File.realpath(tmp)}/root/repo.git ...\n").to_stderr
        expect(status).to eq(0)
        %w[src build inst ccache jobs repo.git].each { |d| expect(File.directory?("#{root}/#{d}")).to be(true) }
        expect(File.symlink?("#{root}/builds.json")).to be(true)
        expect(File.readlink("#{root}/builds.json")).to eq("inst/builds.json")
        expect(spawned.size).to eq(1)
        expect(spawned.first.last(4)).to eq(%w[pgt refresh --only master])
        expect(spawned.first.each_cons(2)).to include(%w[--network none])

        sh("git", "-C", up, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "y")
        expect { described_class.refresh!([], spawn:, root:, upstream: "/nonexistent") }.not_to output.to_stderr
        expect(spawned.size).to eq(2)
        head = IO.popen([ "git", "-C", "#{root}/repo.git", "rev-list", "--count", "HEAD" ], &:read).to_i
        expect(head).to eq(2)
      end
    end

    it "raises with git output when git fails" do
      Dir.mktmpdir do |tmp|
        expect {
          expect { described_class.refresh!([], spawn:, root: "#{tmp}/root", upstream: "#{tmp}/nope") }.to raise_error(RuntimeError, /nope/)
        }.to output(/cloning/).to_stderr
        expect(spawned).to be_empty
      end
    end
  end

  describe ".mechanical!" do
    it "rejects a dir outside jobs and a missing one" do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p("#{root}/other/1/2")
        expect { described_class.mechanical!("#{root}/other/1/2", %w[true], spawn:, root:) }.to raise_error(ArgumentError)
        expect { described_class.mechanical!("#{root}/jobs/1/2", %w[true], spawn:, root:) }.to raise_error(ArgumentError)
        FileUtils.mkdir_p("#{root}/jobs/1")
        expect { described_class.mechanical!("#{root}/jobs/1", %w[true], spawn:, root:) }.to raise_error(ArgumentError)
        expect(spawned).to be_empty
      end
    end

    it "rejects symlinked and dotdot job dirs that leave the jobs tree" do
      Dir.mktmpdir do |tmp|
        root = File.realpath(tmp)
        FileUtils.mkdir_p([ "#{root}/outside/2", "#{root}/jobs/1" ])
        File.symlink("#{root}/outside/2", "#{root}/jobs/1/2")
        File.symlink("#{root}/outside", "#{root}/jobs/3")
        FileUtils.mkdir_p("#{root}/jobs/5/6")
        [ "#{root}/jobs/1/2", "#{root}/jobs/3/2", "#{root}/jobs/1/..", "#{root}/jobs/5/6/../..", "#{root}/jobs/5/6/../../.." ].each do |dir|
          expect { described_class.mechanical!(dir, %w[true], spawn:, root:) }.to raise_error(ArgumentError), dir
        end
        expect(spawned).to be_empty
      end
    end

    it "uses the resolved root everywhere when the root is a symlink" do
      Dir.mktmpdir do |tmp|
        real = File.realpath(tmp)
        FileUtils.mkdir_p("#{real}/real/jobs/1/2")
        File.symlink("#{real}/real", "#{real}/link")
        described_class.mechanical!("#{real}/link/jobs/1/2", %w[pgt matrix], spawn:, root: "#{real}/link")
        argv = spawned.first
        expect(argv).to include("PGT_ROOT=#{real}/real", "PGT_JOB=#{real}/real/jobs/1/2", "#{real}/real/inst:#{real}/real/inst:ro", "#{real}/real/jobs/1/2:#{real}/real/jobs/1/2:rw")
        expect(argv.grep(/link/)).to be_empty
      end
    end

    it "spawns the mechanical container for a job dir" do
      Dir.mktmpdir do |root|
        root = File.realpath(root)
        FileUtils.mkdir_p("#{root}/jobs/1/2")
        expect(described_class.mechanical!("#{root}/jobs/1/2", %w[pgt matrix], spawn:, root:)).to eq(0)
        expect(spawned.first).to include("#{root}/jobs/1/2:#{root}/jobs/1/2:rw")
        expect(spawned.first.last(2)).to eq(%w[pgt matrix])
      end
    end
  end

  describe ".build_image" do
    let(:spawned) { [] }
    let(:spawn) { ->(argv) { spawned << argv; 0 } }
    let(:ctx) { "/ctx" }

    def env(extra)
      stub_const("ENV", ENV.to_hash.except("TRIAGE_CODEX_VERSION", "TRIAGE_CLAUDE_VERSION").merge("ENGINE" => "podman", **extra))
    end

    it "leaves the versions to the Containerfile and says so" do
      env({})
      out = StringIO.new
      expect(described_class.build_image(spawn, context: ctx, out:)).to eq(0)
      expect(spawned).to eq([ [ "podman", "build", "-t", "hackorum-triage", "-f", "#{ctx}/Containerfile", ctx ] ])
      expect(out.string).to eq("codex: npm @openai/codex@<the Containerfile's CODEX_VERSION>\n" \
                               "claude: npm @anthropic-ai/claude-code@<the Containerfile's CLAUDE_VERSION>\n")
    end

    it "passes the versions of the environment and refuses one that is not a version" do
      env("TRIAGE_CODEX_VERSION" => "0.173.1", "TRIAGE_CLAUDE_VERSION" => "2.1.400")
      described_class.build_image(spawn, context: ctx, out: StringIO.new)
      expect(spawned.first.first(6)).to eq([ "podman", "build", "--build-arg", "CODEX_VERSION=0.173.1", "--build-arg",
                                             "CLAUDE_VERSION=2.1.400" ])
      { "TRIAGE_CODEX_VERSION" => "1; rm -rf /", "TRIAGE_CLAUDE_VERSION" => "1.0; rm" }.each do |name, bad|
        env(name => bad)
        expect { described_class.build_image(spawn, context: ctx, out: StringIO.new) }
          .to raise_error(ArgumentError, /#{name} is not a version/)
      end
      expect(spawned.size).to eq(1)
    end
  end
end
